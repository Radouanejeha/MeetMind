import Foundation

public struct Conversation: Sendable, Identifiable, Hashable {
    public let id: UUID
    public var title: String
    public var model: String
    public let createdAt: Date
    public var updatedAt: Date
}

public struct StoredMessage: Sendable, Identifiable, Hashable {
    public let id: UUID
    public let conversationID: UUID
    public let role: ChatMessage.Role
    public var content: String
    public var thinking: String?
    public var model: String?
    public let createdAt: Date
    public var metrics: GenerationMetrics?
    /// True when generation was stopped by the user before completion.
    public var stopped: Bool

    public init(id: UUID = UUID(), conversationID: UUID, role: ChatMessage.Role, content: String,
                thinking: String? = nil, model: String? = nil, createdAt: Date = Date(),
                metrics: GenerationMetrics? = nil, stopped: Bool = false) {
        self.id = id
        self.conversationID = conversationID
        self.role = role
        self.content = content
        self.thinking = thinking
        self.model = model
        self.createdAt = createdAt
        self.metrics = metrics
        self.stopped = stopped
    }
}

public struct ConversationRepository: Sendable {
    let database: Database

    public init(database: Database) { self.database = database }

    public func create(title: String, model: String) async throws -> Conversation {
        let now = Date()
        let c = Conversation(id: UUID(), title: title, model: model, createdAt: now, updatedAt: now)
        try await database.execute(
            "INSERT INTO conversations (id, title, model, created_at, updated_at) VALUES (?, ?, ?, ?, ?)",
            [.text(c.id.uuidString), .text(title), .text(model), SQLiteValue(now), SQLiteValue(now)])
        return c
    }

    public func list() async throws -> [Conversation] {
        try await database.query("SELECT * FROM conversations ORDER BY updated_at DESC").compactMap { row in
            guard let id = row.string("id").flatMap(UUID.init(uuidString:)) else { return nil }
            return Conversation(id: id, title: row.string("title") ?? "", model: row.string("model") ?? "",
                                createdAt: row.date("created_at") ?? .distantPast,
                                updatedAt: row.date("updated_at") ?? .distantPast)
        }
    }

    public func rename(_ id: UUID, to title: String) async throws {
        try await database.execute("UPDATE conversations SET title = ? WHERE id = ?", [.text(title), .text(id.uuidString)])
    }

    public func delete(_ id: UUID) async throws {
        try await database.execute("DELETE FROM conversations WHERE id = ?", [.text(id.uuidString)])
    }

    public func messages(in conversationID: UUID) async throws -> [StoredMessage] {
        try await database.query(
            "SELECT * FROM messages WHERE conversation_id = ? ORDER BY created_at, rowid",
            [.text(conversationID.uuidString)]
        ).compactMap { row in
            guard let id = row.string("id").flatMap(UUID.init(uuidString:)),
                  let role = row.string("role").flatMap(ChatMessage.Role.init(rawValue:)) else { return nil }
            let metrics = GenerationMetrics(promptTokens: row.int("prompt_tokens"), outputTokens: row.int("output_tokens"),
                                            totalMs: row.double("total_ms"), loadMs: row.double("load_ms"),
                                            tokensPerSecond: row.double("tokens_per_second"))
            return StoredMessage(id: id, conversationID: conversationID, role: role,
                                 content: row.string("content") ?? "", thinking: row.string("thinking"),
                                 model: row.string("model"), createdAt: row.date("created_at") ?? .distantPast,
                                 metrics: metrics.outputTokens == nil && metrics.totalMs == nil ? nil : metrics,
                                 stopped: row.int("stopped") == 1)
        }
    }

    public func append(_ m: StoredMessage) async throws {
        try await database.transaction { db in
            try db.execute(
                """
                INSERT INTO messages (id, conversation_id, role, content, thinking, model, created_at,
                    prompt_tokens, output_tokens, total_ms, load_ms, tokens_per_second, stopped)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                [.text(m.id.uuidString), .text(m.conversationID.uuidString), .text(m.role.rawValue),
                 .text(m.content), SQLiteValue(m.thinking), SQLiteValue(m.model), SQLiteValue(m.createdAt),
                 SQLiteValue(m.metrics?.promptTokens), SQLiteValue(m.metrics?.outputTokens),
                 SQLiteValue(m.metrics?.totalMs), SQLiteValue(m.metrics?.loadMs),
                 SQLiteValue(m.metrics?.tokensPerSecond), SQLiteValue(m.stopped)])
            try db.execute("UPDATE conversations SET updated_at = ? WHERE id = ?",
                           [SQLiteValue(m.createdAt), .text(m.conversationID.uuidString)])
        }
    }
}
