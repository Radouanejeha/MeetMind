import Foundation

/// Composition root for non-UI services. Created once at launch.
public struct CoreContainer: Sendable {
    public let paths: AppPaths
    public let database: Database
    public let settingsRepository: SettingsRepository
    public let audit: AuditLogRepository
    public let conversations: ConversationRepository
    public let meetings: MeetingRepository
    public let keychain: KeychainStore
    public let resourceMonitor: ResourceMonitor
    public let services: ServiceRegistry

    /// Creates folders, configures logging, opens and migrates the database, loads settings.
    public static func bootstrap(paths: AppPaths, keychain: KeychainStore = KeychainStore()) async throws -> (CoreContainer, AppSettings) {
        try paths.createDirectories()
        LogSystem.configure(directory: paths.url(.logs), level: .info)
        let log = Log("bootstrap")
        let database = try Database(url: paths.databaseURL)
        let version = try await database.migrate(Schema.migrations)
        log.info("database ready at schema v\(version)")

        let settingsRepository = SettingsRepository(database: database)
        let settings: AppSettings
        do {
            settings = try await settingsRepository.load()
        } catch {
            log.error("settings unreadable, using defaults: \(error.localizedDescription)")
            settings = AppSettings()
        }
        LogSystem.setLevel(settings.logging.level)

        let container = CoreContainer(paths: paths, database: database, settingsRepository: settingsRepository,
                                      audit: AuditLogRepository(database: database),
                                      conversations: ConversationRepository(database: database),
                                      meetings: MeetingRepository(database: database),
                                      keychain: keychain, resourceMonitor: ResourceMonitor(),
                                      services: ServiceRegistry())
        return (container, settings)
    }

    public func makeOllamaClient(settings: AppSettings) -> OllamaClient {
        OllamaClient(baseURL: settings.ollamaURL ?? OllamaClient.defaultURL,
                     requestTimeout: settings.ollama.requestTimeoutSeconds)
    }

    /// Registers the services shown on the dashboard. Phase-gated components report
    /// their real installation state; nothing is simulated.
    public func registerServices(ollama: OllamaClient) async {
        await services.register(DatabaseService(database: database))
        await services.register(OllamaService(client: ollama))
        await services.register(WhisperService(paths: paths))
        await services.register(AnalyticsService(paths: paths))
    }

    /// Applies retention: deletes meetings (and their transcripts) older than the configured period.
    public func applyRetention(_ settings: AppSettings) async {
        let removed = (try? await meetings.purge(olderThanDays: settings.retention.meetingRetentionDays)) ?? 0
        if removed > 0 {
            try? await audit.record(actor: "system", action: "retention.purge", detail: "\(removed) meetings")
        }
    }

    /// Creates a timestamped database backup in `backups/`.
    public func backupDatabase() async throws -> URL {
        let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
            .replacingOccurrences(of: ":", with: "-")
        let destination = paths.url(.backups).appendingPathComponent("meetmind-\(stamp).sqlite")
        try await database.backup(to: destination)
        try await audit.record(action: "database.backup", detail: destination.lastPathComponent)
        return destination
    }
}
