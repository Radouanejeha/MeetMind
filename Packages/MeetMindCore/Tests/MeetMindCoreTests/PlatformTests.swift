import Foundation
import Testing
@testable import MeetMindCore

@Suite("Database")
struct DatabaseTests {
    @Test func migrationsReachLatestVersionAndAreIdempotent() async throws {
        let db = try Database(url: nil)
        #expect(try await db.migrate(Schema.migrations) == Schema.latestVersion)
        #expect(try await db.migrate(Schema.migrations) == Schema.latestVersion)
        let tables = try await db.query("SELECT name FROM sqlite_master WHERE type = 'table'").compactMap { $0.string("name") }
        for expected in ["settings", "audit_log", "conversations", "messages", "model_benchmarks"] {
            #expect(tables.contains(expected))
        }
    }

    @Test func roundTripsAllValueTypes() async throws {
        let db = try Database(url: nil)
        try await db.executeScript("CREATE TABLE t (i INTEGER, r REAL, s TEXT, b BLOB, n TEXT)")
        try await db.execute("INSERT INTO t VALUES (?, ?, ?, ?, ?)",
                             [.integer(42), .real(3.5), .text("مرحبا – hello"), .blob(Data([1, 2, 3])), .null])
        let row = try #require(try await db.query("SELECT * FROM t").first)
        #expect(row.int("i") == 42)
        #expect(row.double("r") == 3.5)
        #expect(row.string("s") == "مرحبا – hello")
        #expect(row.data("b") == Data([1, 2, 3]))
        #expect(row.values["n"] == .null)
    }

    @Test func failedTransactionRollsBack() async throws {
        let db = try Database(url: nil)
        try await db.executeScript("CREATE TABLE t (v INTEGER NOT NULL)")
        await #expect(throws: DatabaseError.self) {
            try await db.transaction { db in
                try db.execute("INSERT INTO t VALUES (1)")
                try db.execute("INSERT INTO t VALUES (NULL)")
            }
        }
        #expect(try await db.query("SELECT COUNT(*) AS c FROM t").first?.int("c") == 0)
    }

    @Test func invalidSQLThrows() async throws {
        let db = try Database(url: nil)
        await #expect(throws: DatabaseError.self) { try await db.query("SELEC nonsense") }
    }

    @Test func fileDatabaseBackupIsIntact() async throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try Database(url: dir.appendingPathComponent("a.sqlite"))
        try await db.migrate(Schema.migrations)
        try await AuditLogRepository(database: db).record(action: "test")
        let backupURL = dir.appendingPathComponent("backup.sqlite")
        try await db.backup(to: backupURL)
        let restored = try Database(url: backupURL)
        #expect(try await restored.integrityCheck())
        #expect(try await restored.userVersion() == Schema.latestVersion)
        #expect(try await AuditLogRepository(database: restored).recent().count == 1)
    }
}

@Suite("Redactor")
struct RedactorTests {
    @Test func redactsGoogleKeys() {
        let text = "calling TTS with AIzaSyA1234567890abcdefghijklmnopqrstuv"
        #expect(!Redactor.redact(text).contains("SyA1234567890"))
    }

    @Test func redactsBearerTokensAndJWTs() {
        let text = "Authorization: Bearer abc.def-ghi eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N"
        let r = Redactor.redact(text)
        #expect(!r.contains("abc.def-ghi"))
        #expect(!r.contains("dozjgNryP4J3"))
    }

    @Test func redactsKeyValueSecrets() {
        let r = Redactor.redact(#"url?key=supersecret&x=1 {"password": "hunter2"} client_secret=zzz"#)
        #expect(!r.contains("supersecret"))
        #expect(!r.contains("hunter2"))
        #expect(!r.contains("zzz"))
        #expect(r.contains("x=1"))
    }

    @Test func leavesOrdinaryTextAlone() {
        let text = "Failure rate rose from 1.2% to 3.4% in October"
        #expect(Redactor.redact(text) == text)
    }

    @Test func masksSecrets() {
        #expect(Redactor.mask("AIzaSyABCDEFGHIJKLMNOP3xQ") == "AIza••••••••3xQ")
        #expect(Redactor.mask("short") == "•••••")
    }
}

@Suite("Logging")
struct LoggingTests {
    @Test func fileLogIsRedacted() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let writer = FileLogWriter(directory: dir)
        writer.write(Redactor.redact("token=abcdef123456"))
        writer.flush()
        let lines = writer.tail(maxLines: 10)
        #expect(lines.count == 1)
        #expect(!lines[0].contains("abcdef123456"))
    }

    @Test func rotatesWhenFull() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let writer = FileLogWriter(directory: dir, maxBytes: 200, maxFiles: 3)
        for i in 0..<50 { writer.write("line \(i) " + String(repeating: "x", count: 40)) }
        writer.flush()
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("meetmind.1.log").path))
    }
}

@Suite("Settings")
struct SettingsTests {
    @Test func defaultsRoundTrip() async throws {
        let repo = SettingsRepository(database: try await makeMigratedDatabase())
        #expect(try await repo.load() == AppSettings())
        var s = AppSettings()
        s.ollama.endpoint = "http://localhost:11434"
        s.models.reasoningModel = "qwen3.5:9b"
        s.privacy.localOnlyMode = true
        s.logging.level = .debug
        try await repo.save(s)
        #expect(try await repo.load() == s)
    }

    @Test func missingKeysFallBackToDefaults() throws {
        let partial = Data(#"{"ollama":{"endpoint":"http://10.0.0.2:11434"},"unknownFutureKey":1}"#.utf8)
        let s = try SettingsCoding.decode(partial, defaults: AppSettings())
        #expect(s.ollama.endpoint == "http://10.0.0.2:11434")
        #expect(s.ollama.contextTokens == AppSettings.Ollama().contextTokens)
        #expect(s.retention == AppSettings.Retention())
    }

    @Test func validation() {
        var s = AppSettings()
        #expect(s.validationErrors().isEmpty)
        s.ollama.endpoint = "not a url"
        s.ollama.contextTokens = 10
        #expect(s.validationErrors().count == 2)
    }
}

@Suite("Keychain", .serialized)
struct KeychainTests {
    let store = KeychainStore(service: "ai.meetmind.tests.\(UUID().uuidString)")

    @Test func setGetReplaceRemove() throws {
        let account = SecretKey.googleCloudTTSAPIKey
        defer { try? store.remove(account) }
        #expect(try store.get(account) == nil)
        try store.set("first-value", for: account)
        #expect(try store.get(account) == "first-value")
        try store.set("rotated-value", for: account)
        #expect(try store.get(account) == "rotated-value")
        try store.remove(account)
        #expect(!store.contains(account))
        try store.remove(account) // removing twice is fine
    }
}

@Suite("Platform")
struct PlatformTests {
    @Test func resourceMonitorReportsPlausibleValues() async throws {
        let monitor = ResourceMonitor()
        let first = await monitor.sample()
        #expect(first.cpuUsage == nil)
        #expect(first.memoryTotalBytes == ProcessInfo.processInfo.physicalMemory)
        #expect(first.memoryUsedBytes > 0 && first.memoryUsedBytes <= first.memoryTotalBytes)
        #expect(first.appFootprintBytes > 0)
        try await Task.sleep(for: .milliseconds(300))
        let second = await monitor.sample()
        let cpu = try #require(second.cpuUsage)
        #expect((0...1).contains(cpu))
    }

    @Test func appPathsCreateAllFolders() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(root: root)
        try paths.createDirectories()
        for folder in AppPaths.Folder.allCases {
            var isDir: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: paths.url(folder).path, isDirectory: &isDir) && isDir.boolValue)
        }
        #expect(paths.databaseURL.path.hasSuffix("database/meetmind.sqlite"))
    }

    @Test func serviceRegistryTracksLifecycle() async throws {
        struct FakeService: ManagedService {
            let id = "fake"
            let displayName = "Fake"
            func health() async -> ServiceState { .running("ok") }
        }
        let registry = ServiceRegistry()
        await registry.register(FakeService())
        #expect(await registry.snapshot().first?.state == .unknown)
        await registry.startAll()
        #expect(await registry.snapshot().first?.state == .running("ok"))
        await registry.stopAll()
        #expect(await registry.snapshot().first?.state == .stopped)
    }

    @Test func bootstrapCreatesWorkingContainer() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (core, settings) = try await CoreContainer.bootstrap(paths: AppPaths(root: root))
        #expect(settings == AppSettings())
        #expect(try await core.database.userVersion() == Schema.latestVersion)
        let backup = try await core.backupDatabase()
        #expect(FileManager.default.fileExists(atPath: backup.path))
    }
}

@Suite("Saved meeting links")
struct MeetingLinkTests {
    @Test func linksPersistAcrossRestarts() async throws {
        let db = try await makeMigratedDatabase()
        let repo = SettingsRepository(database: db)
        var s = AppSettings()
        s.meetingLinks.lastLink = "https://teams.microsoft.com/meet/123?p=abc"
        s.meetingLinks.saved = [.init(name: "Weekly ops review", url: "https://teams.microsoft.com/meet/123?p=abc")]
        try await repo.save(s)
        let loaded = try await repo.load()
        #expect(loaded.meetingLinks.lastLink == "https://teams.microsoft.com/meet/123?p=abc")
        #expect(loaded.meetingLinks.saved.map(\.name) == ["Weekly ops review"])
        // Settings saved before this feature still load (empty list).
        let old = try SettingsCoding.decode(Data(#"{"ollama":{"endpoint":"http://127.0.0.1:11434"}}"#.utf8), defaults: AppSettings())
        #expect(old.meetingLinks.saved.isEmpty)
    }
}
