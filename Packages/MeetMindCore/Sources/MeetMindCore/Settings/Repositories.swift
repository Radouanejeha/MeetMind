import Foundation

public struct SettingsRepository: Sendable {
    static let key = "app_settings"
    let database: Database

    public init(database: Database) { self.database = database }

    public func load() async throws -> AppSettings {
        guard let json = try await database.query("SELECT value FROM settings WHERE key = ?", [.text(Self.key)])
            .first?.string("value") else { return AppSettings() }
        return try SettingsCoding.decode(Data(json.utf8), defaults: AppSettings())
    }

    public func save(_ settings: AppSettings) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = String(decoding: try encoder.encode(settings), as: UTF8.self)
        try await database.execute(
            """
            INSERT INTO settings (key, value, updated_at) VALUES (?, ?, ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at
            """,
            [.text(Self.key), .text(json), SQLiteValue(Date())])
    }
}

public struct AuditEntry: Sendable, Identifiable, Equatable {
    public let id: Int
    public let timestamp: Date
    public let actor: String
    public let action: String
    public let detail: String
}

/// Append-only audit trail. Details are redacted before storage.
public struct AuditLogRepository: Sendable {
    let database: Database

    public init(database: Database) { self.database = database }

    public func record(actor: String = "user", action: String, detail: String = "") async throws {
        try await database.execute(
            "INSERT INTO audit_log (timestamp, actor, action, detail) VALUES (?, ?, ?, ?)",
            [SQLiteValue(Date()), .text(actor), .text(action), .text(Redactor.redact(detail))])
    }

    public func recent(limit: Int = 100) async throws -> [AuditEntry] {
        try await database.query("SELECT * FROM audit_log ORDER BY id DESC LIMIT ?", [.integer(Int64(limit))])
            .map { row in
                AuditEntry(id: row.int("id") ?? 0, timestamp: row.date("timestamp") ?? .distantPast,
                           actor: row.string("actor") ?? "", action: row.string("action") ?? "",
                           detail: row.string("detail") ?? "")
            }
    }
}
