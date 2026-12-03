import Foundation

/// Storage layout under `~/Library/Application Support/MeetMindAI/`.
public struct AppPaths: Sendable, Equatable {
    public enum Folder: String, CaseIterable, Sendable {
        case config, database
        case knowledgeBases = "knowledge_bases"
        case vectorStore = "vector_store"
        case meetings, transcripts, reports, charts, presentations, models, cache, logs, temp, backups
    }

    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// The production location in the user's Application Support directory.
    public static func standard(fileManager: FileManager = .default) throws -> AppPaths {
        let support = try fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                          appropriateFor: nil, create: true)
        return AppPaths(root: support.appendingPathComponent("MeetMindAI", isDirectory: true))
    }

    public func url(_ folder: Folder) -> URL {
        root.appendingPathComponent(folder.rawValue, isDirectory: true)
    }

    public var databaseURL: URL { url(.database).appendingPathComponent("meetmind.sqlite") }

    /// Creates every folder (idempotent). The root is excluded from nothing; callers may
    /// exclude `cache`/`temp` from backups.
    public func createDirectories(fileManager: FileManager = .default) throws {
        for folder in Folder.allCases {
            try fileManager.createDirectory(at: url(folder), withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
        }
        for transient in [Folder.cache, .temp] {
            var u = url(transient)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? u.setResourceValues(values)
        }
    }
}
