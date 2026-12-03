import Foundation

/// Logical knowledge collections (isolated by a `category` filter in one vector collection).
public enum KnowledgeCategory: String, Codable, Sendable, CaseIterable, Identifiable {
    case meeting, screen, problem, technical, project, decisionAction = "decision_action", document, businessIntelligence = "bi"

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .meeting: "Meeting knowledge"
        case .screen: "Screen intelligence"
        case .problem: "Business problems"
        case .technical: "Technical knowledge"
        case .project: "Project knowledge"
        case .decisionAction: "Decisions & actions"
        case .document: "Documents"
        case .businessIntelligence: "Business intelligence"
        }
    }
}

/// One unit of organisational knowledge with full provenance.
public struct KnowledgeItem: Sendable, Identifiable, Hashable, Codable {
    public var id = UUID()
    public var category: KnowledgeCategory
    /// screen | conversation_segment | problem | decision | action | risk | summary | analysis | technical | project
    public var kind: String
    public var meetingID: UUID?
    public var meetingTitle: String?
    public var meetingDate: Date?
    public var capturedAt = Date()
    /// Offset into the meeting (seconds), for exact transcript citations.
    public var offset: TimeInterval?
    public var title: String
    public var contentType: String?
    /// The text that is embedded and searched (summary).
    public var text: String
    /// Structured extraction (JSON) — e.g. the full screen insight or segment analysis.
    public var detailJSON: String?
    public var ocrText: String?
    public var numbers: [String] = []
    public var screenshotPath: String?
    public var fingerprint: [UInt8]?
    /// Transcript entry ids this item was derived from.
    public var relatedEntryIDs: [UUID] = []
    public var project: String?
    public var status = "indexed"
    /// Where it came from: "screen:display", "transcript", "consolidation", "background-analyst"…
    public var provenance: String

    public init(category: KnowledgeCategory, kind: String, meeting: MeetingRecord?, title: String, text: String, provenance: String) {
        self.category = category
        self.kind = kind
        self.meetingID = meeting?.id
        self.meetingTitle = meeting?.title
        self.meetingDate = meeting?.startedAt
        self.title = title
        self.text = text
        self.provenance = provenance
    }

    /// Citation such as “Ops review · 21 Nov 2026 · 12:40 · Shared screen”.
    public var citation: String {
        var parts: [String] = [meetingTitle ?? "Knowledge"]
        if let d = meetingDate { parts.append(d.formatted(date: .abbreviated, time: .omitted)) }
        if let o = offset { parts.append(String(format: "%02d:%02d", Int(o) / 60, Int(o) % 60)) }
        parts.append(kind.replacingOccurrences(of: "_", with: " "))
        return parts.joined(separator: " · ")
    }
}

public struct KnowledgeHit: Sendable, Hashable {
    public let item: KnowledgeItem
    public let score: Double
}

/// Persistent meeting/screen/problem knowledge: SQLite (metadata, FTS5 keyword index and vectors).
/// Learning happens only through indexing and retrieval; model weights are never changed.
public struct MeetingKnowledgeStore: Sendable {
    public static let collection = "meetmind_knowledge"

    let database: Database
    let vectors: VectorStore?
    let ollama: OllamaClient
    let embeddingModel: String?
    private let log = Log("knowledge")

    public init(database: Database, vectors: VectorStore?, ollama: OllamaClient, embeddingModel: String?) {
        self.database = database
        self.vectors = vectors
        self.ollama = ollama
        self.embeddingModel = embeddingModel
    }

    // MARK: Write

    /// Adds an item unless a near-duplicate from the same meeting already exists. Returns the stored
    /// item (or the existing duplicate) and links it to related knowledge from earlier meetings.
    @discardableResult
    public func add(_ item: KnowledgeItem) async throws -> (item: KnowledgeItem, duplicate: Bool) {
        if let dup = try await findDuplicate(of: item) { return (dup, true) }
        var stored = item
        let encoder = JSONEncoder()
        try await database.execute(
            """
            INSERT INTO knowledge_items (id, category, kind, meeting_id, meeting_title, meeting_date, captured_at, offset_ms, title,
                content_type, text, detail_json, ocr_text, numbers_json, screenshot_path, fingerprint, related_entry_ids, project,
                status, provenance, embedded)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
            """,
            [.text(item.id.uuidString), .text(item.category.rawValue), .text(item.kind), SQLiteValue(item.meetingID?.uuidString),
             SQLiteValue(item.meetingTitle), SQLiteValue(item.meetingDate), SQLiteValue(item.capturedAt),
             item.offset.map { .integer(Int64($0 * 1_000)) } ?? .null, .text(item.title), SQLiteValue(item.contentType), .text(item.text),
             SQLiteValue(item.detailJSON), SQLiteValue(item.ocrText), .text(String(decoding: try encoder.encode(item.numbers), as: UTF8.self)),
             SQLiteValue(item.screenshotPath), item.fingerprint.map { .blob(Data($0)) } ?? .null,
             .text(item.relatedEntryIDs.map(\.uuidString).joined(separator: ",")), SQLiteValue(item.project), .text(item.status),
             .text(item.provenance)])
        if let vector = await embed(item.title + "\n" + item.text), let vectors {
            do {
                try await vectors.ensureCollection(Self.collection, dimension: vector.count)
                try await vectors.upsert(Self.collection, points: [(id: item.id.uuidString.lowercased(), vector: vector, payload: [
                    "doc_id": item.meetingID?.uuidString ?? "none", "category": item.category.rawValue, "kind": item.kind,
                ])])
                try await database.execute("UPDATE knowledge_items SET embedded = 1 WHERE id = ?", [.text(item.id.uuidString)])
                try await linkRelated(item, vector: vector)
            } catch {
                log.warning("vector indexing deferred: \(error.localizedDescription)")
                stored.status = "pending_embedding"
                _ = try? await database.execute("UPDATE knowledge_items SET status = 'pending_embedding' WHERE id = ?", [.text(item.id.uuidString)])
            }
        }
        return (stored, false)
    }

    /// Duplicate = same meeting & kind and (same screen fingerprint or ≥ 85% identical words).
    func findDuplicate(of item: KnowledgeItem) async throws -> KnowledgeItem? {
        guard let mid = item.meetingID else { return nil }
        let rows = try await database.query(
            "SELECT * FROM knowledge_items WHERE meeting_id = ? AND kind = ? ORDER BY captured_at DESC LIMIT 25",
            [.text(mid.uuidString), .text(item.kind)])
        for existing in rows.compactMap(Self.item) {
            if let a = item.fingerprint, let b = existing.fingerprint, ImageHash.changedFraction(a, b) <= 0.01 { return existing }
            if Self.similarity(item.text + " " + (item.ocrText ?? ""), existing.text + " " + (existing.ocrText ?? "")) >= 0.85 { return existing }
        }
        return nil
    }

    static func similarity(_ a: String, _ b: String) -> Double {
        let wa = Set(EchoFilter.words(a)), wb = Set(EchoFilter.words(b))
        guard !wa.isEmpty, !wb.isEmpty else { return 0 }
        return Double(wa.intersection(wb).count) / Double(wa.union(wb).count)
    }

    /// Links an item to similar knowledge from other meetings (recurring problems, follow-ups).
    private func linkRelated(_ item: KnowledgeItem, vector: [Double]) async throws {
        guard let vectors else { return }
        for hit in try await vectors.search(Self.collection, vector: vector, limit: 8) where hit.id != item.id.uuidString.lowercased() && hit.score >= 0.72 {
            guard let other = try await get(hit.id), other.meetingID != item.meetingID else { continue }
            try await database.execute("INSERT OR IGNORE INTO knowledge_links (from_id, to_id, relation, score) VALUES (?, ?, 'related', ?)",
                                       [.text(item.id.uuidString), .text(other.id.uuidString), .real(hit.score)])
        }
    }

    private func embed(_ text: String) async -> [Double]? {
        guard let embeddingModel else { return nil }
        return try? await ollama.embed(model: embeddingModel, inputs: [String(text.prefix(4_000))]).first
    }

    // MARK: Read

    public func get(_ id: String) async throws -> KnowledgeItem? {
        try await database.query("SELECT * FROM knowledge_items WHERE lower(id) = lower(?)", [.text(id)]).first.flatMap(Self.item)
    }

    public func items(inMeeting id: UUID, categories: [KnowledgeCategory]? = nil) async throws -> [KnowledgeItem] {
        try await database.query("SELECT * FROM knowledge_items WHERE meeting_id = ? ORDER BY captured_at", [.text(id.uuidString)])
            .compactMap(Self.item).filter { categories?.contains($0.category) ?? true }
    }

    /// Items from earlier meetings linked to `item`.
    public func related(to item: KnowledgeItem) async throws -> [KnowledgeItem] {
        try await database.query(
            "SELECT k.* FROM knowledge_links l JOIN knowledge_items k ON k.id = l.to_id WHERE l.from_id = ? ORDER BY l.score DESC LIMIT 5",
            [.text(item.id.uuidString)]).compactMap(Self.item)
    }

    /// Hybrid search (vectors + BM25, reciprocal rank fusion) with category/meeting filters.
    public func search(_ query: String, categories: [KnowledgeCategory]? = nil, excludingMeeting: UUID? = nil,
                       onlyMeeting: UUID? = nil, limit: Int = 8) async throws -> [KnowledgeHit] {
        var fused: [String: Double] = [:]
        let k = 60.0
        if let vectors, let v = await embed(query) {
            for (rank, hit) in try await vectors.search(Self.collection, vector: v, limit: limit * 4).enumerated() {
                fused[hit.id.lowercased(), default: 0] += 1 / (k + Double(rank + 1))
            }
        }
        let terms = query.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).filter { $0.count > 2 }.map { "\"\($0)\"" }
        if !terms.isEmpty {
            let rows = try await database.query(
                "SELECT k.id FROM knowledge_fts f JOIN knowledge_items k ON k.rowid = f.rowid WHERE knowledge_fts MATCH ? ORDER BY rank LIMIT ?",
                [.text(terms.joined(separator: " OR ")), .integer(Int64(limit * 4))])
            for (rank, row) in rows.enumerated() {
                if let id = row.string("id") { fused[id.lowercased(), default: 0] += 1 / (k + Double(rank + 1)) }
            }
        }
        var hits: [KnowledgeHit] = []
        for (id, score) in fused.sorted(by: { $0.value > $1.value }) {
            guard let item = try await get(id) else { continue }
            if let categories, !categories.contains(item.category) { continue }
            if let ex = excludingMeeting, item.meetingID == ex { continue }
            if let only = onlyMeeting, item.meetingID != only { continue }
            hits.append(KnowledgeHit(item: item, score: score))
            if hits.count >= limit { break }
        }
        return hits
    }

    /// Prompt-ready evidence with numbered citations (oldest first for timelines).
    public static func evidenceBlock(_ hits: [KnowledgeHit], chronological: Bool = false) -> String {
        let ordered = chronological ? hits.sorted { ($0.item.meetingDate ?? $0.item.capturedAt) < ($1.item.meetingDate ?? $1.item.capturedAt) } : hits
        return ordered.enumerated().map { "[K\($0.offset + 1)] (\($0.element.item.citation))\n\($0.element.item.title): \($0.element.item.text)" }
            .joined(separator: "\n\n")
    }

    // MARK: Governance

    /// Deletes all knowledge of a meeting (SQLite + vectors).
    public func deleteMeetingKnowledge(_ meetingID: UUID) async throws {
        if let vectors { try await vectors.deletePoints(Self.collection, documentID: meetingID.uuidString) }
        let shots = try await database.query("SELECT screenshot_path FROM knowledge_items WHERE meeting_id = ? AND screenshot_path IS NOT NULL",
                                             [.text(meetingID.uuidString)]).compactMap { $0.string("screenshot_path") }
        for path in shots { try? FileManager.default.removeItem(atPath: path) }
        try await database.execute("DELETE FROM knowledge_items WHERE meeting_id = ?", [.text(meetingID.uuidString)])
    }

    /// Screenshot retention: removes stored screenshots older than `days` (summaries are kept).
    @discardableResult
    public func purgeScreenshots(olderThanDays days: Int) async throws -> Int {
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        let rows = try await database.query("SELECT id, screenshot_path FROM knowledge_items WHERE screenshot_path IS NOT NULL AND captured_at < ?",
                                            [SQLiteValue(cutoff)])
        for row in rows {
            if let path = row.string("screenshot_path") { try? FileManager.default.removeItem(atPath: path) }
            try await database.execute("UPDATE knowledge_items SET screenshot_path = NULL WHERE id = ?", [.text(row.string("id") ?? "")])
        }
        return rows.count
    }

    /// Re-embeds items whose vector indexing failed earlier (e.g. Ollama was unavailable).
    @discardableResult
    public func retryPendingEmbeddings(limit: Int = 50) async -> Int {
        guard let rows = try? await database.query("SELECT * FROM knowledge_items WHERE embedded = 0 LIMIT ?", [.integer(Int64(limit))]) else { return 0 }
        var done = 0
        for item in rows.compactMap(Self.item) {
            guard let v = await embed(item.title + "\n" + item.text), let vectors else { continue }
            do {
                try await vectors.ensureCollection(Self.collection, dimension: v.count)
                try await vectors.upsert(Self.collection, points: [(id: item.id.uuidString.lowercased(), vector: v, payload: [
                    "doc_id": item.meetingID?.uuidString ?? "none", "category": item.category.rawValue, "kind": item.kind])])
                try await database.execute("UPDATE knowledge_items SET embedded = 1, status = 'indexed' WHERE id = ?", [.text(item.id.uuidString)])
                done += 1
            } catch { continue }
        }
        return done
    }

    public func counts() async throws -> [KnowledgeCategory: Int] {
        var out: [KnowledgeCategory: Int] = [:]
        for row in try await database.query("SELECT category, COUNT(*) AS c FROM knowledge_items GROUP BY category") {
            if let c = row.string("category").flatMap(KnowledgeCategory.init(rawValue:)) { out[c] = row.int("c") ?? 0 }
        }
        return out
    }

    static func item(_ row: SQLiteRow) -> KnowledgeItem? {
        guard let id = row.string("id").flatMap(UUID.init(uuidString:)),
              let category = row.string("category").flatMap(KnowledgeCategory.init(rawValue:)) else { return nil }
        var item = KnowledgeItem(category: category, kind: row.string("kind") ?? "", meeting: nil, title: row.string("title") ?? "",
                                 text: row.string("text") ?? "", provenance: row.string("provenance") ?? "")
        item.id = id
        item.meetingID = row.string("meeting_id").flatMap(UUID.init(uuidString:))
        item.meetingTitle = row.string("meeting_title")
        item.meetingDate = row.date("meeting_date")
        item.capturedAt = row.date("captured_at") ?? .distantPast
        item.offset = row.int("offset_ms").map { Double($0) / 1_000 }
        item.contentType = row.string("content_type")
        item.detailJSON = row.string("detail_json")
        item.ocrText = row.string("ocr_text")
        item.numbers = row.string("numbers_json").flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? []
        item.screenshotPath = row.string("screenshot_path")
        item.fingerprint = row.data("fingerprint").map { [UInt8]($0) }
        item.relatedEntryIDs = (row.string("related_entry_ids") ?? "").split(separator: ",").compactMap { UUID(uuidString: String($0)) }
        item.project = row.string("project")
        item.status = row.string("status") ?? ""
        return item
    }
}
