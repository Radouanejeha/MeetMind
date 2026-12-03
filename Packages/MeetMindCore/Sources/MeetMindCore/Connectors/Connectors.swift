import Foundation
import PDFKit

// MARK: - Connector configuration (secrets live in the Keychain, never here)

public enum ConnectorKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case sqlite, postgresql, mysql, sqlserver, oracle, rest

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .sqlite: "SQLite"
        case .postgresql: "PostgreSQL"
        case .mysql: "MySQL"
        case .sqlserver: "Microsoft SQL Server"
        case .oracle: "Oracle Database"
        case .rest: "REST API (JSON)"
        }
    }
    public var isDatabase: Bool { self != .rest }
    public var defaultPort: Int? {
        switch self {
        case .postgresql: 5432
        case .mysql: 3306
        case .sqlserver: 1433
        case .oracle: 1521
        default: nil
        }
    }
}

public enum RESTAuth: String, Codable, Sendable, CaseIterable {
    case none, apiKeyHeader, bearer, oauth2ClientCredentials
}

public struct ConnectorConfig: Codable, Sendable, Hashable, Identifiable {
    public var id = UUID()
    public var name: String
    public var kind: ConnectorKind
    // Database
    public var path = ""
    public var host = ""
    public var port: Int?
    public var database = ""
    public var user = ""
    public var timeoutSeconds = 30
    public var rowLimit = 10_000
    // REST
    public var baseURL = ""
    public var auth: RESTAuth = .none
    public var apiKeyHeader = "X-API-Key"
    public var tokenURL = ""
    public var clientID = ""
    public var recordsPath = ""
    public var nextPagePath = ""
    public var maxPages = 20
    public var requestsPerSecond = 2.0

    public init(name: String, kind: ConnectorKind) {
        self.name = name
        self.kind = kind
        self.port = kind.defaultPort
    }

    public var secretKey: String { SecretKey.connector(id) }

    /// Connection description for the worker; the secret is added only at call time.
    func workerJSON(secret: String?) -> JSONValue {
        var o: [String: JSONValue] = ["type": .string(kind.rawValue), "name": .string(name), "timeout_seconds": .number(Double(timeoutSeconds))]
        if kind == .sqlite { o["path"] = .string(path) } else {
            o["host"] = .string(host)
            o["port"] = .number(Double(port ?? kind.defaultPort ?? 0))
            o["database"] = .string(database)
            o["user"] = .string(user)
            if let secret { o["password"] = .string(secret) }
        }
        return .object(o)
    }
}

public struct ConnectorStore: Sendable {
    let database: Database
    let keychain: KeychainStore
    let audit: AuditLogRepository

    public init(database: Database, keychain: KeychainStore, audit: AuditLogRepository) {
        self.database = database
        self.keychain = keychain
        self.audit = audit
    }

    public func list() async throws -> [ConnectorConfig] {
        try await database.query("SELECT config_json FROM connectors ORDER BY name").compactMap {
            $0.string("config_json").flatMap { try? JSONDecoder().decode(ConnectorConfig.self, from: Data($0.utf8)) }
        }
    }

    public func save(_ c: ConnectorConfig, secret: String?) async throws {
        if let secret, !secret.isEmpty { try keychain.set(secret, for: c.secretKey) }
        try await database.execute(
            "INSERT INTO connectors (id, name, kind, config_json, created_at) VALUES (?, ?, ?, ?, ?) ON CONFLICT(id) DO UPDATE SET name = excluded.name, config_json = excluded.config_json",
            [.text(c.id.uuidString), .text(c.name), .text(c.kind.rawValue), .text(String(decoding: try JSONEncoder().encode(c), as: UTF8.self)), SQLiteValue(Date())])
        try await audit.record(action: "connector.saved", detail: "\(c.name) (\(c.kind.rawValue))")
    }

    public func delete(_ c: ConnectorConfig) async throws {
        try keychain.remove(c.secretKey)
        try await database.execute("DELETE FROM connectors WHERE id = ?", [.text(c.id.uuidString)])
        try await audit.record(action: "connector.deleted", detail: c.name)
    }

    func secret(_ c: ConnectorConfig) -> String? { try? keychain.get(c.secretKey) }
}

// MARK: - Data access (read-only)

public struct QueryResult: Sendable {
    public let datasetKey: String
    public let columns: [String]
    public let rows: [JSONValue]
    public let rowCount: Int
    public let truncated: Bool
    public let provenance: JSONValue
}

public struct DataConnectorService: Sendable {
    let engine: AnalyticsEngine
    let store: ConnectorStore
    let session: URLSession

    public init(engine: AnalyticsEngine, store: ConnectorStore, session: URLSession = .shared) {
        self.engine = engine
        self.store = store
        self.session = session
    }

    public func schema(_ c: ConnectorConfig) async throws -> [String: [String]] {
        let r = try await engine.call("sql_schema", ["connection": c.workerJSON(secret: store.secret(c))], timeout: .seconds(c.timeoutSeconds + 10))
        return r["tables"].objectValue.mapValues { $0.arrayValue.map { "\($0["name"].stringValue ?? "") (\($0["type"].stringValue ?? ""))" } }
    }

    /// Runs a read-only SELECT (validated in the worker; connection opened read-only) and audits it.
    public func query(_ c: ConnectorConfig, sql: String) async throws -> QueryResult {
        let started = Date()
        do {
            let r = try await engine.call("sql_query", ["connection": c.workerJSON(secret: store.secret(c)), "sql": .string(sql),
                                                        "limit": .number(Double(c.rowLimit))], timeout: .seconds(c.timeoutSeconds + 10))
            try await store.audit.record(action: "connector.query", detail: "\(c.name): \(r["row_count"].intValue ?? 0) rows in \(Int(Date().timeIntervalSince(started) * 1000)) ms; sql-sha256=\(Self.hash(sql))")
            return QueryResult(datasetKey: r["dataset_key"].stringValue ?? "", columns: r["columns"].arrayValue.compactMap(\.stringValue),
                               rows: r["rows"].arrayValue, rowCount: r["row_count"].intValue ?? 0, truncated: r["truncated"].boolValue ?? false,
                               provenance: r["provenance"])
        } catch {
            try? await store.audit.record(action: "connector.query.rejected", detail: "\(c.name): \(error.localizedDescription)")
            throw error
        }
    }

    static func hash(_ s: String) -> String {
        var h: UInt64 = 1469598103934665603
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return String(h, radix: 16)
    }

    /// GET from a REST API with auth, pagination and rate limiting; registers the records for analysis.
    public func fetchREST(_ c: ConnectorConfig, path: String) async throws -> QueryResult {
        guard var url = URL(string: path, relativeTo: URL(string: c.baseURL)) else { throw URLError(.badURL) }
        let secret = store.secret(c)
        var token: String?
        if c.auth == .oauth2ClientCredentials { token = try await oauthToken(c, secret: secret) }
        var records: [JSONValue] = []
        for page in 0..<max(1, c.maxPages) {
            if page > 0 { try await Task.sleep(for: .milliseconds(Int(1000 / max(c.requestsPerSecond, 0.1)))) }
            var req = URLRequest(url: url, timeoutInterval: TimeInterval(c.timeoutSeconds))
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            switch c.auth {
            case .apiKeyHeader: req.setValue(secret, forHTTPHeaderField: c.apiKeyHeader)
            case .bearer: req.setValue("Bearer \(secret ?? "")", forHTTPHeaderField: "Authorization")
            case .oauth2ClientCredentials: req.setValue("Bearer \(token ?? "")", forHTTPHeaderField: "Authorization")
            case .none: break
            }
            let (data, response) = try await session.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 429 { try await Task.sleep(for: .seconds(2)); continue }
            guard (200..<300).contains(status) else { throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "HTTP \(status) from \(url.host ?? "")"]) }
            let json = try JSONValue.decode(data)
            let items = Self.value(at: c.recordsPath, in: json)
            records += items.arrayValue.isEmpty && items.objectValue.isEmpty == false ? [items] : items.arrayValue
            guard !c.nextPagePath.isEmpty, let next = Self.value(at: c.nextPagePath, in: json).stringValue, !next.isEmpty,
                  let nextURL = URL(string: next, relativeTo: url) else { break }
            url = nextURL
        }
        let flat = records.map(Self.flatten)
        let r = try await engine.call("register_records", ["records": .array(flat), "source": .string("\(c.name) \(path)"),
                                                           "retrieved_at": .string(Date().formatted(.iso8601))])
        try await store.audit.record(action: "connector.rest", detail: "\(c.name) \(path): \(flat.count) records")
        return QueryResult(datasetKey: r["dataset_key"].stringValue ?? "", columns: r["columns"].arrayValue.compactMap(\.stringValue),
                           rows: r["rows"].arrayValue, rowCount: r["row_count"].intValue ?? 0, truncated: false, provenance: r["provenance"])
    }

    private func oauthToken(_ c: ConnectorConfig, secret: String?) async throws -> String {
        guard let url = URL(string: c.tokenURL) else { throw URLError(.badURL) }
        var req = URLRequest(url: url, timeoutInterval: TimeInterval(c.timeoutSeconds))
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let enc: (String) -> String = { $0.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "" }
        req.httpBody = Data("grant_type=client_credentials&client_id=\(enc(c.clientID))&client_secret=\(enc(secret ?? ""))".utf8)
        let (data, _) = try await session.data(for: req)
        guard let token = try JSONValue.decode(data)["access_token"].stringValue else { throw URLError(.userAuthenticationRequired) }
        return token
    }

    static func value(at path: String, in json: JSONValue) -> JSONValue {
        path.split(separator: ".").reduce(json) { $0[String($1)] }
    }

    /// Flattens nested objects to dotted columns (one level of arrays is kept as JSON text).
    static func flatten(_ v: JSONValue) -> JSONValue {
        var out: [String: JSONValue] = [:]
        func walk(_ prefix: String, _ value: JSONValue) {
            switch value {
            case .object(let o): for (k, x) in o { walk(prefix.isEmpty ? k : "\(prefix).\(k)", x) }
            case .array: out[prefix] = .string(value.jsonString)
            default: out[prefix] = value
            }
        }
        walk("", v)
        return .object(out)
    }
}

// MARK: - Web research

public struct WebSource: Sendable, Hashable, Codable, Identifiable {
    public var id: String { url }
    public let url: String
    public let title: String
    public let published: String?
    public let retrievedAt: Date
    public let excerpt: String
}

public struct ResearchResult: Sendable, Codable {
    public let question: String
    public let answer: String
    public let sources: [WebSource]
    public let citedNumbers: [Int]
}

public enum WebResearchError: Error, LocalizedError {
    case disabled(String)
    case noResults

    public var errorDescription: String? {
        switch self {
        case .disabled(let why): "Web research is off: \(why). Enable it in Settings → Privacy."
        case .noResults: "No web results were found."
        }
    }
}

/// Controlled external research: search → fetch pages → extract text → answer with numbered URL
/// citations. Only the search query and page requests leave the Mac.
public struct WebResearchService: Sendable {
    let session: URLSession
    let ollama: OllamaClient
    let model: String
    private let log = Log("research")

    public init(ollama: OllamaClient, model: String, session: URLSession = .shared) {
        self.ollama = ollama
        self.model = model
        self.session = session
    }

    public static func check(_ settings: AppSettings) throws {
        if settings.privacy.localOnlyMode { throw WebResearchError.disabled("Local-only mode is on") }
        if !settings.privacy.webResearchEnabled { throw WebResearchError.disabled("it has not been enabled") }
    }

    /// DuckDuckGo HTML endpoint (no API key). Returns (title, url) pairs.
    public func search(_ query: String, limit: Int = 6) async throws -> [(title: String, url: String)] {
        var c = URLComponents(string: "https://html.duckduckgo.com/html/")!
        c.queryItems = [URLQueryItem(name: "q", value: query)]
        var req = URLRequest(url: c.url!, timeoutInterval: 20)
        req.setValue("Mozilla/5.0 (Macintosh) MeetMindAI/0.5", forHTTPHeaderField: "User-Agent")
        let (data, _) = try await session.data(for: req)
        return Self.parseResults(String(decoding: data, as: UTF8.self), limit: limit)
    }

    static func parseResults(_ html: String, limit: Int) -> [(title: String, url: String)] {
        let regex = try! NSRegularExpression(pattern: #"<a[^>]+class="result__a"[^>]+href="([^"]+)"[^>]*>(.*?)</a>"#, options: [.dotMatchesLineSeparators])
        var out: [(String, String)] = []
        for m in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let hr = Range(m.range(at: 1), in: html), let tr = Range(m.range(at: 2), in: html) else { continue }
            var href = String(html[hr]).replacingOccurrences(of: "&amp;", with: "&")
            if let comps = URLComponents(string: href.hasPrefix("//") ? "https:" + href : href),
               let uddg = comps.queryItems?.first(where: { $0.name == "uddg" })?.value { href = uddg }
            guard href.hasPrefix("http"), !href.contains("duckduckgo.com/y.js") else { continue }
            let title = DocumentParser.htmlToText(String(html[tr])).trimmingCharacters(in: .whitespacesAndNewlines)
            if !out.contains(where: { $0.1 == href }) { out.append((title, href)) }
            if out.count >= limit { break }
        }
        return out
    }

    public func fetch(_ url: URL, title: String) async -> WebSource? {
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.setValue("Mozilla/5.0 (Macintosh) MeetMindAI/0.5", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: req), (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        let type = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? ""
        var text = ""
        var published: String?
        if type.contains("pdf") || url.pathExtension.lowercased() == "pdf" {
            text = PDFDocument(data: data)?.string ?? ""
        } else {
            let html = String(decoding: data, as: UTF8.self)
            published = Self.publicationDate(html)
            text = DocumentParser.htmlToText(html)
        }
        let cleaned = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        guard cleaned.count > 200 else { return nil }
        return WebSource(url: url.absoluteString, title: title, published: published, retrievedAt: Date(), excerpt: String(cleaned.prefix(3_500)))
    }

    static func publicationDate(_ html: String) -> String? {
        for pattern in [#"article:published_time"\s+content="([^"]+)""#, #"<time[^>]+datetime="([^"]+)""#, #""datePublished"\s*:\s*"([^"]+)""#] {
            if let r = html.range(of: pattern, options: .regularExpression),
               let inner = html[r].range(of: #"\d{4}-\d{2}-\d{2}"#, options: .regularExpression) {
                return String(html[r][inner])
            }
        }
        return nil
    }

    public func research(_ question: String, internalContext: String? = nil) async throws -> ResearchResult {
        let hits = try await search(question)
        guard !hits.isEmpty else { throw WebResearchError.noResults }
        let sources = await withTaskGroup(of: (Int, WebSource?).self) { group in
            for (i, hit) in hits.enumerated() {
                group.addTask { (i, URL(string: hit.url).map { _ in () } == nil ? nil : await fetch(URL(string: hit.url)!, title: hit.title)) }
            }
            var out: [(Int, WebSource)] = []
            for await (i, s) in group { if let s { out.append((i, s)) } }
            return out.sorted { $0.0 < $1.0 }.map(\.1).prefix(5)
        }
        guard !sources.isEmpty else { throw WebResearchError.noResults }
        let evidence = sources.enumerated().map { "[\($0.offset + 1)] \($0.element.title) — \($0.element.url)\(($0.element.published).map { " (published \($0))" } ?? "")\n\($0.element.excerpt)" }
            .joined(separator: "\n\n")
        var prompt = "EXTERNAL WEB SOURCES:\n\(evidence)\n\n"
        if let internalContext, !internalContext.isEmpty { prompt += "INTERNAL INFORMATION (label as internal):\n\(internalContext)\n\n" }
        prompt += "Question: \(question)"
        let system = ChatService.systemPrompt + """

        Answer using the web sources. Cite each claim with its source number like [2]. Clearly label what comes from EXTERNAL web sources,
        what comes from INTERNAL information, and what is your own interpretation. Mention publication dates when relevant. If the sources
        disagree or are outdated, say so.
        """
        let response = try await ollama.chat(ChatRequest(model: model, messages: [ChatMessage(role: .system, content: system), ChatMessage(role: .user, content: prompt)],
                                                         think: false, options: GenerationOptions(temperature: 0.2, numCtx: GenerationOptions.sharedContext), keepAlive: "30m"))
        let (answer, cited) = KnowledgeService.validateCitations(response.message?.content ?? "", sourceCount: sources.count)
        log.info("research sources=\(sources.count) cited=\(cited)")
        return ResearchResult(question: question, answer: answer, sources: Array(sources), citedNumbers: cited)
    }
}

public struct ResearchRepository: Sendable {
    let database: Database
    public init(database: Database) { self.database = database }

    public func save(_ r: ResearchResult) async throws {
        try await database.execute("INSERT INTO research (id, question, created_at, answer, sources_json) VALUES (?, ?, ?, ?, ?)",
                                   [.text(UUID().uuidString), .text(r.question), SQLiteValue(Date()), .text(r.answer),
                                    .text(String(decoding: try JSONEncoder().encode(r.sources), as: UTF8.self))])
    }

    public func recent(limit: Int = 30) async throws -> [ResearchResult] {
        try await database.query("SELECT * FROM research ORDER BY created_at DESC LIMIT ?", [.integer(Int64(limit))]).compactMap { row in
            let sources = (row.string("sources_json")).flatMap { try? JSONDecoder().decode([WebSource].self, from: Data($0.utf8)) } ?? []
            return ResearchResult(question: row.string("question") ?? "", answer: row.string("answer") ?? "", sources: sources, citedNumbers: [])
        }
    }
}
