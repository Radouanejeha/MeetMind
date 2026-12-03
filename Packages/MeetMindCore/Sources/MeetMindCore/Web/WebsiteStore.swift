import Foundation

// MARK: - Models

public struct WebsiteConfiguration: Codable, Sendable, Equatable {
    public enum Rendering: String, Codable, Sendable, CaseIterable, Identifiable {
        case auto, always, never
        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .auto: "Automatic (when a page needs JavaScript)"
            case .always: "Always render with a browser"
            case .never: "Never (HTML only)"
            }
        }
    }
    public enum SyncFrequency: String, Codable, Sendable, CaseIterable, Identifiable {
        case manual, daily, weekly
        public var id: String { rawValue }
        public var interval: TimeInterval? { self == .daily ? 86_400 : self == .weekly ? 604_800 : nil }
    }
    public enum Trust: String, Codable, Sendable, CaseIterable, Identifiable {
        case low, standard, high
        public var id: String { rawValue }
        /// Retrieval weight relative to other knowledge (websites are not more authoritative by default).
        public var weight: Double { self == .low ? 0.8 : self == .high ? 1.15 : 1.0 }
    }

    public var maxDepth = 5
    public var maxPages = 500
    public var maxDownloadMB = 20
    public var concurrency = 3
    public var requestDelayMs = 500
    public var includeSubdomains = false
    public var approvedSubdomains: [String] = []
    public var includePatterns: [String] = []
    public var excludePatterns: [String] = []
    public var includeDocuments = false
    public var allowedExtensions: [String] = ["pdf", "docx", "doc", "xlsx", "pptx", "csv", "txt", "md", "json", "xml"]
    public var rendering: Rendering = .auto
    public var respectRobots = true
    public var syncFrequency: SyncFrequency = .manual
    public var syncOnStartup = false
    /// ISO 639-1 codes; empty = every language.
    public var preferredLanguages: [String] = []
    /// Administrator-approved internal hosts (internal-network mode). Empty = public sites only.
    public var approvedInternalHosts: [String] = []
    /// Remove pages from the index when they disappear from the website.
    public var deleteRemovedPages = true
    public var trust: Trust = .standard

    public init() {}
}

public struct WebsiteSource: Sendable, Identifiable, Hashable {
    public enum Status: String, Sendable {
        case idle, crawling, paused, completed, partial, stopped, failed
        public var title: String {
            switch self {
            case .idle: "Not crawled"
            case .crawling: "Crawling"
            case .paused: "Paused"
            case .completed: "Complete"
            case .partial: "Incomplete (limits or restrictions)"
            case .stopped: "Stopped"
            case .failed: "Failed"
            }
        }
    }
    public let id: UUID
    public var name: String
    public var rootURL: URL
    public var host: String
    public var description: String
    public var knowledgeBaseID: UUID?
    /// The knowledge base was created for this website (deleted with it).
    public var ownsKnowledgeBase: Bool
    public var configuration: WebsiteConfiguration
    public var status: Status
    public var statusMessage: String?
    public var createdAt: Date
    public var lastCrawlAt: Date?
    public var lastSuccessAt: Date?
    public var generation: Int

    public init(id: UUID, name: String, rootURL: URL, host: String, description: String, knowledgeBaseID: UUID?, ownsKnowledgeBase: Bool,
                configuration: WebsiteConfiguration, status: Status, statusMessage: String?, createdAt: Date, lastCrawlAt: Date?,
                lastSuccessAt: Date?, generation: Int) {
        self.id = id; self.name = name; self.rootURL = rootURL; self.host = host; self.description = description
        self.knowledgeBaseID = knowledgeBaseID; self.ownsKnowledgeBase = ownsKnowledgeBase; self.configuration = configuration
        self.status = status; self.statusMessage = statusMessage; self.createdAt = createdAt; self.lastCrawlAt = lastCrawlAt
        self.lastSuccessAt = lastSuccessAt; self.generation = generation
    }

    public static func == (a: WebsiteSource, b: WebsiteSource) -> Bool {
        a.id == b.id && a.status == b.status && a.lastCrawlAt == b.lastCrawlAt && a.name == b.name && a.configuration == b.configuration
            && a.statusMessage == b.statusMessage
    }
    public func hash(into h: inout Hasher) { h.combine(id) }
}

public struct WebsitePage: Sendable, Identifiable, Hashable {
    public enum Status: String, Sendable, CaseIterable {
        case queued, fetching, indexed, unchanged, failed, skipped, excluded, removed, deindexed
        public var title: String {
            switch self {
            case .queued: "Queued"
            case .fetching: "Fetching"
            case .indexed: "Indexed"
            case .unchanged: "Unchanged"
            case .failed: "Failed"
            case .skipped: "Skipped"
            case .excluded: "Excluded"
            case .removed: "Removed from site"
            case .deindexed: "Index deleted"
            }
        }
        public var isIndexed: Bool { self == .indexed || self == .unchanged }
    }
    public enum Kind: String, Sendable { case page, document }

    public let id: UUID
    public let websiteID: UUID
    public var url: String
    public var canonicalURL: String?
    public var title: String?
    public var description: String?
    public var language: String?
    public var h1: String?
    public var contentHash: String?
    public var etag: String?
    public var lastModified: String?
    public var publishedAt: Date?
    public var httpStatus: Int?
    public var status: Status
    public var kind: Kind
    public var depth: Int
    public var discoveredVia: String
    public var documentID: UUID?
    public var chunkCount: Int
    public var contentBytes: Int
    public var seenGeneration: Int
    public var attempts: Int
    public var lastCrawledAt: Date?
    public var errorMessage: String?
}

public struct WebsiteCrawlJob: Sendable, Identifiable, Hashable {
    public let id: UUID
    public let websiteID: UUID
    public var kind: String
    public var status: String
    public var startedAt: Date
    public var completedAt: Date?
    public var discovered: Int
    public var processed: Int
    public var failed: Int
    public var skipped: Int
    public var unchanged: Int
    public var removed: Int
    public var limitReached: Bool
    public var notes: String?
}

public struct WebsiteHistoryEntry: Sendable, Identifiable, Hashable {
    public let id: Int
    public let pageURL: String?
    public let action: String
    public let status: String
    public let timestamp: Date
    public let details: String?
}

public struct WebsiteStats: Sendable, Equatable {
    public var discovered = 0
    public var indexed = 0
    public var queued = 0
    public var failed = 0
    public var skipped = 0
    public var chunks = 0
    public var contentBytes = 0
    public var indexBytes = 0
    public init() {}
}

// MARK: - Store (SQLite)

/// Crawl metadata, queue, page records and synchronisation state.
public struct WebsiteStore: Sendable {
    let database: Database

    public init(database: Database) { self.database = database }

    // Websites

    public func save(_ w: WebsiteSource) async throws {
        let config = String(data: try JSONEncoder().encode(w.configuration), encoding: .utf8) ?? "{}"
        try await database.execute(
            """
            INSERT INTO website_sources (id, name, root_url, normalized_host, description, collection_id, configuration_json, status, status_message,
                                         created_at, updated_at, last_crawl_at, last_success_at, generation, owns_collection)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET name = excluded.name, description = excluded.description, collection_id = excluded.collection_id,
              configuration_json = excluded.configuration_json, status = excluded.status, status_message = excluded.status_message,
              updated_at = excluded.updated_at, last_crawl_at = excluded.last_crawl_at, last_success_at = excluded.last_success_at,
              generation = excluded.generation
            """,
            [.text(w.id.uuidString), .text(w.name), .text(w.rootURL.absoluteString), .text(w.host), .text(w.description),
             SQLiteValue(w.knowledgeBaseID?.uuidString), .text(config), .text(w.status.rawValue), SQLiteValue(w.statusMessage),
             SQLiteValue(w.createdAt), SQLiteValue(Date()), SQLiteValue(w.lastCrawlAt), SQLiteValue(w.lastSuccessAt), .integer(Int64(w.generation)),
             SQLiteValue(w.ownsKnowledgeBase)])
    }

    public func websites() async throws -> [WebsiteSource] {
        try await database.query("SELECT * FROM website_sources ORDER BY name COLLATE NOCASE").compactMap(Self.website)
    }

    public func website(_ id: UUID) async throws -> WebsiteSource? {
        try await database.query("SELECT * FROM website_sources WHERE id = ?", [.text(id.uuidString)]).first.flatMap(Self.website)
    }

    public func deleteWebsite(_ id: UUID) async throws {
        try await database.execute("DELETE FROM website_sources WHERE id = ?", [.text(id.uuidString)])
    }

    static func website(_ r: SQLiteRow) -> WebsiteSource? {
        guard let id = r.string("id").flatMap(UUID.init(uuidString:)), let url = r.string("root_url").flatMap(URL.init(string:)) else { return nil }
        let config = r.string("configuration_json").flatMap { try? SettingsCoding.decode(Data($0.utf8), defaults: WebsiteConfiguration()) } ?? WebsiteConfiguration()
        return WebsiteSource(id: id, name: r.string("name") ?? url.host ?? "", rootURL: url, host: r.string("normalized_host") ?? url.host ?? "",
                             description: r.string("description") ?? "", knowledgeBaseID: r.string("collection_id").flatMap(UUID.init(uuidString:)),
                             ownsKnowledgeBase: (r.int("owns_collection") ?? 0) != 0, configuration: config, status: WebsiteSource.Status(rawValue: r.string("status") ?? "") ?? .idle,
                             statusMessage: r.string("status_message"), createdAt: r.date("created_at") ?? Date(),
                             lastCrawlAt: r.date("last_crawl_at"), lastSuccessAt: r.date("last_success_at"), generation: r.int("generation") ?? 0)
    }

    // Pages (the persistent crawl queue)

    /// Adds a URL to the queue if unknown; a known page from an earlier crawl is re-queued once per generation.
    /// Returns true when the URL was newly discovered.
    @discardableResult
    public func enqueue(websiteID: UUID, url: String, depth: Int, via: String, kind: WebsitePage.Kind, generation: Int) async throws -> Bool {
        let inserted = try await database.execute(
            """
            INSERT OR IGNORE INTO website_pages (id, website_id, url, crawl_status, kind, depth, discovered_via, seen_generation)
            VALUES (?, ?, ?, 'queued', ?, ?, ?, ?)
            """, [.text(UUID().uuidString), .text(websiteID.uuidString), .text(url), .text(kind.rawValue), .integer(Int64(depth)), .text(via),
                  .integer(Int64(generation))])
        if inserted > 0 { return true }
        try await database.execute(
            """
            UPDATE website_pages SET crawl_status = 'queued', seen_generation = ?, depth = MIN(depth, ?)
            WHERE website_id = ? AND url = ? AND seen_generation < ? AND crawl_status NOT IN ('excluded', 'fetching', 'queued')
            """, [.integer(Int64(generation)), .integer(Int64(depth)), .text(websiteID.uuidString), .text(url), .integer(Int64(generation))])
        return false
    }

    /// Claims the next queued pages (shallowest first) and marks them as fetching.
    public func claim(websiteID: UUID, limit: Int) async throws -> [WebsitePage] {
        try await database.transaction { db in
            let rows = try db.query("SELECT * FROM website_pages WHERE website_id = ? AND crawl_status = 'queued' ORDER BY depth, rowid LIMIT ?",
                                    [.text(websiteID.uuidString), .integer(Int64(limit))])
            let pages = rows.compactMap(Self.page)
            for p in pages { _ = try db.execute("UPDATE website_pages SET crawl_status = 'fetching' WHERE id = ?", [.text(p.id.uuidString)]) }
            return pages
        }
    }

    public func update(_ p: WebsitePage) async throws {
        try await database.execute(
            """
            UPDATE website_pages SET canonical_url = ?, title = ?, description = ?, language = ?, h1 = ?, content_hash = ?, etag = ?,
              last_modified = ?, published_at = ?, http_status = ?, crawl_status = ?, kind = ?, doc_id = ?, chunk_count = ?, content_bytes = ?,
              seen_generation = ?, attempts = ?, last_crawled_at = ?, error_message = ?
            WHERE id = ?
            """,
            [SQLiteValue(p.canonicalURL), SQLiteValue(p.title), SQLiteValue(p.description), SQLiteValue(p.language), SQLiteValue(p.h1),
             SQLiteValue(p.contentHash), SQLiteValue(p.etag), SQLiteValue(p.lastModified), SQLiteValue(p.publishedAt), SQLiteValue(p.httpStatus),
             .text(p.status.rawValue), .text(p.kind.rawValue), SQLiteValue(p.documentID?.uuidString), .integer(Int64(p.chunkCount)),
             .integer(Int64(p.contentBytes)), .integer(Int64(p.seenGeneration)), .integer(Int64(p.attempts)), SQLiteValue(p.lastCrawledAt),
             SQLiteValue(p.errorMessage), .text(p.id.uuidString)])
    }

    public func pages(websiteID: UUID, status: WebsitePage.Status? = nil, limit: Int = 5_000) async throws -> [WebsitePage] {
        var sql = "SELECT * FROM website_pages WHERE website_id = ?"
        var params: [SQLiteValue] = [.text(websiteID.uuidString)]
        if let status { sql += " AND crawl_status = ?"; params.append(.text(status.rawValue)) }
        sql += " ORDER BY depth, url LIMIT ?"
        params.append(.integer(Int64(limit)))
        return try await database.query(sql, params).compactMap(Self.page)
    }

    public func page(_ id: UUID) async throws -> WebsitePage? {
        try await database.query("SELECT * FROM website_pages WHERE id = ?", [.text(id.uuidString)]).first.flatMap(Self.page)
    }

    public func page(websiteID: UUID, url: String) async throws -> WebsitePage? {
        try await database.query("SELECT * FROM website_pages WHERE website_id = ? AND url = ?", [.text(websiteID.uuidString), .text(url)]).first.flatMap(Self.page)
    }

    /// Another indexed page of the website with identical content (duplicate detection).
    public func indexedPage(websiteID: UUID, contentHash: String, excluding id: UUID) async throws -> WebsitePage? {
        try await database.query(
            "SELECT * FROM website_pages WHERE website_id = ? AND content_hash = ? AND id != ? AND crawl_status IN ('indexed', 'unchanged') LIMIT 1",
            [.text(websiteID.uuidString), .text(contentHash), .text(id.uuidString)]).first.flatMap(Self.page)
    }

    public func setStatus(_ status: WebsitePage.Status, websiteID: UUID, where current: [WebsitePage.Status], message: String? = nil) async throws -> Int {
        let list = current.map { "'\($0.rawValue)'" }.joined(separator: ",")
        return try await database.execute("UPDATE website_pages SET crawl_status = ?, error_message = COALESCE(?, error_message) WHERE website_id = ? AND crawl_status IN (\(list))",
                                          [.text(status.rawValue), SQLiteValue(message), .text(websiteID.uuidString)])
    }

    /// Pages already processed in this crawl generation (for the page limit).
    public func processedCount(websiteID: UUID, generation: Int) async throws -> Int {
        try await database.query("SELECT COUNT(*) AS n FROM website_pages WHERE website_id = ? AND seen_generation = ? AND crawl_status IN ('indexed', 'unchanged', 'failed')",
                                 [.text(websiteID.uuidString), .integer(Int64(generation))]).first?.int("n") ?? 0
    }

    public func requeue(pageID: UUID) async throws {
        try await database.execute("UPDATE website_pages SET crawl_status = 'queued' WHERE id = ? AND crawl_status != 'fetching'", [.text(pageID.uuidString)])
    }

    /// Pages that were indexed before but not seen in this crawl generation (removed from the site).
    public func unseenIndexedPages(websiteID: UUID, generation: Int) async throws -> [WebsitePage] {
        try await database.query("SELECT * FROM website_pages WHERE website_id = ? AND seen_generation < ? AND crawl_status IN ('indexed', 'unchanged')",
                                 [.text(websiteID.uuidString), .integer(Int64(generation))]).compactMap(Self.page)
    }

    public func stats(websiteID: UUID) async throws -> WebsiteStats {
        let rows = try await database.query("SELECT crawl_status, COUNT(*) AS n, SUM(chunk_count) AS chunks, SUM(content_bytes) AS bytes FROM website_pages WHERE website_id = ? GROUP BY crawl_status",
                                            [.text(websiteID.uuidString)])
        var s = WebsiteStats()
        for r in rows {
            let n = r.int("n") ?? 0
            s.discovered += n
            s.contentBytes += r.int("bytes") ?? 0
            switch WebsitePage.Status(rawValue: r.string("crawl_status") ?? "") {
            case .indexed, .unchanged: s.indexed += n; s.chunks += r.int("chunks") ?? 0
            case .queued, .fetching: s.queued += n
            case .failed: s.failed += n
            case .skipped, .excluded: s.skipped += n
            default: break
            }
        }
        s.indexBytes = try await database.query(
            "SELECT COALESCE(SUM(LENGTH(c.text)), 0) AS b FROM kb_chunks c JOIN website_pages p ON p.doc_id = c.doc_id WHERE p.website_id = ?",
            [.text(websiteID.uuidString)]).first?.int("b") ?? 0
        return s
    }

    /// Text of a page's indexed chunks (extraction result).
    public func chunkTexts(documentID: UUID) async throws -> [(heading: String?, text: String)] {
        try await database.query("SELECT heading, text FROM kb_chunks WHERE doc_id = ? ORDER BY ordinal", [.text(documentID.uuidString)])
            .map { ($0.string("heading"), $0.string("text") ?? "") }
    }

    /// After a crash or quit, pages being fetched go back to the queue and crawls become resumable.
    public func recoverInterruptedCrawls() async throws -> Int {
        try await database.execute("UPDATE website_pages SET crawl_status = 'queued' WHERE crawl_status = 'fetching'")
        return try await database.execute("UPDATE website_sources SET status = 'paused', status_message = 'Interrupted when MeetMind closed — resume to continue.' WHERE status = 'crawling'")
    }

    static func page(_ r: SQLiteRow) -> WebsitePage? {
        guard let id = r.string("id").flatMap(UUID.init(uuidString:)), let site = r.string("website_id").flatMap(UUID.init(uuidString:)) else { return nil }
        return WebsitePage(id: id, websiteID: site, url: r.string("url") ?? "", canonicalURL: r.string("canonical_url"), title: r.string("title"),
                           description: r.string("description"), language: r.string("language"), h1: r.string("h1"), contentHash: r.string("content_hash"),
                           etag: r.string("etag"), lastModified: r.string("last_modified"), publishedAt: r.date("published_at"),
                           httpStatus: r.int("http_status"), status: WebsitePage.Status(rawValue: r.string("crawl_status") ?? "") ?? .queued,
                           kind: WebsitePage.Kind(rawValue: r.string("kind") ?? "") ?? .page, depth: r.int("depth") ?? 0,
                           discoveredVia: r.string("discovered_via") ?? "link", documentID: r.string("doc_id").flatMap(UUID.init(uuidString:)),
                           chunkCount: r.int("chunk_count") ?? 0, contentBytes: r.int("content_bytes") ?? 0, seenGeneration: r.int("seen_generation") ?? 0,
                           attempts: r.int("attempts") ?? 0, lastCrawledAt: r.date("last_crawled_at"), errorMessage: r.string("error_message"))
    }

    // Jobs and history

    public func saveJob(_ j: WebsiteCrawlJob, configuration: WebsiteConfiguration? = nil) async throws {
        let snapshot = configuration.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
        try await database.execute(
            """
            INSERT INTO website_crawl_jobs (id, website_id, kind, status, started_at, completed_at, discovered_count, processed_count, failed_count,
                                            skipped_count, unchanged_count, removed_count, limit_reached, configuration_snapshot, notes)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET status = excluded.status, completed_at = excluded.completed_at, discovered_count = excluded.discovered_count,
              processed_count = excluded.processed_count, failed_count = excluded.failed_count, skipped_count = excluded.skipped_count,
              unchanged_count = excluded.unchanged_count, removed_count = excluded.removed_count, limit_reached = excluded.limit_reached, notes = excluded.notes
            """,
            [.text(j.id.uuidString), .text(j.websiteID.uuidString), .text(j.kind), .text(j.status), SQLiteValue(j.startedAt), SQLiteValue(j.completedAt),
             .integer(Int64(j.discovered)), .integer(Int64(j.processed)), .integer(Int64(j.failed)), .integer(Int64(j.skipped)),
             .integer(Int64(j.unchanged)), .integer(Int64(j.removed)), SQLiteValue(j.limitReached), SQLiteValue(snapshot), SQLiteValue(j.notes)])
    }

    public func jobs(websiteID: UUID, limit: Int = 30) async throws -> [WebsiteCrawlJob] {
        try await database.query("SELECT * FROM website_crawl_jobs WHERE website_id = ? ORDER BY started_at DESC LIMIT ?",
                                 [.text(websiteID.uuidString), .integer(Int64(limit))]).compactMap { r in
            guard let id = r.string("id").flatMap(UUID.init(uuidString:)) else { return nil }
            return WebsiteCrawlJob(id: id, websiteID: websiteID, kind: r.string("kind") ?? "", status: r.string("status") ?? "",
                                   startedAt: r.date("started_at") ?? Date(), completedAt: r.date("completed_at"),
                                   discovered: r.int("discovered_count") ?? 0, processed: r.int("processed_count") ?? 0, failed: r.int("failed_count") ?? 0,
                                   skipped: r.int("skipped_count") ?? 0, unchanged: r.int("unchanged_count") ?? 0, removed: r.int("removed_count") ?? 0,
                                   limitReached: (r.int("limit_reached") ?? 0) != 0, notes: r.string("notes"))
        }
    }

    public func log(websiteID: UUID, page: WebsitePage?, action: String, status: String, details: String? = nil) async {
        _ = try? await database.execute("INSERT INTO website_crawl_history (website_id, page_id, page_url, action, status, timestamp, details_json) VALUES (?, ?, ?, ?, ?, ?, ?)",
                                        [.text(websiteID.uuidString), SQLiteValue(page?.id.uuidString), SQLiteValue(page?.url), .text(action), .text(status),
                                         SQLiteValue(Date()), SQLiteValue(details)])
    }

    public func history(websiteID: UUID, limit: Int = 300) async throws -> [WebsiteHistoryEntry] {
        try await database.query("SELECT * FROM website_crawl_history WHERE website_id = ? ORDER BY id DESC LIMIT ?",
                                 [.text(websiteID.uuidString), .integer(Int64(limit))]).map {
            WebsiteHistoryEntry(id: $0.int("id") ?? 0, pageURL: $0.string("page_url"), action: $0.string("action") ?? "", status: $0.string("status") ?? "",
                                timestamp: $0.date("timestamp") ?? Date(), details: $0.string("details_json"))
        }
    }
}
