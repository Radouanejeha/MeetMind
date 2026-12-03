import CryptoKit
import Foundation

public struct KnowledgeBase: Sendable, Identifiable, Hashable {
    public let id: UUID
    public var name: String
    public var description: String
    public let createdAt: Date
    public var embeddingModel: String
    public var documentCount: Int
    public var chunkCount: Int

    public var collection: String { "kb_" + id.uuidString.lowercased().replacingOccurrences(of: "-", with: "") }
}

public struct KnowledgeDocument: Sendable, Identifiable, Hashable {
    public enum Status: String, Sendable { case indexed, failed, indexing }
    public let id: UUID
    public let knowledgeBaseID: UUID
    public var title: String
    public var path: String
    public var status: Status
    public var error: String?
    public var chunkCount: Int
    public var pageCount: Int?
    public var usedOCR: Bool
    public var ingestedAt: Date
    public var fileHash: String
}

/// A retrieved passage with verifiable provenance.
public struct RetrievedPassage: Sendable, Identifiable, Hashable {
    public let id: String
    public let documentID: UUID
    public let documentTitle: String
    public let path: String
    public let knowledgeBase: String
    public let page: Int?
    public let heading: String?
    public let text: String
    public let score: Double
    /// When the source was indexed (websites: when the page was crawled).
    public var indexedAt: Date? = nil

    /// True for website pages and files downloaded from a website.
    public var isWebSource: Bool { path.hasPrefix("http://") || path.hasPrefix("https://") }

    /// Human-readable citation such as “Risk Policy.pdf, p. 4 — Operational risk”, or for a
    /// website “API Security — https://example.com/docs/security”.
    public var citation: String {
        if isWebSource {
            var s = documentTitle.isEmpty ? path : documentTitle
            if let heading, !heading.isEmpty, heading != documentTitle { s += " › \(heading)" }
            return s + " — " + path
        }
        var s = URL(fileURLWithPath: path).lastPathComponent
        if let page { s += ", p. \(page)" }
        if let heading, !heading.isEmpty { s += " — \(heading)" }
        return s
    }
}

public struct GroundedAnswer: Sendable {
    public let text: String
    /// Only passages actually cited in `text` (numbers validated).
    public let citations: [(number: Int, passage: RetrievedPassage)]
    public let retrieved: [RetrievedPassage]
    public let insufficientEvidence: Bool
}

public struct IngestProgress: Sendable {
    public let file: String
    public let completed: Int
    public let total: Int
}

/// Splits parsed sections into overlapping chunks that keep page/heading provenance.
public enum TextChunker {
    public static func chunks(_ sections: [ParsedSection], targetCharacters: Int = 900, overlap: Int = 150) -> [ParsedSection] {
        var output: [ParsedSection] = []
        for section in sections {
            if section.kind == .table || section.text.count <= targetCharacters {
                output.append(section)
                continue
            }
            let sentences = SpeechText.sentences(in: section.text)
            var current = ""
            for sentence in sentences {
                if current.count + sentence.count > targetCharacters, !current.isEmpty {
                    output.append(ParsedSection(text: current, page: section.page, heading: section.heading))
                    current = String(current.suffix(overlap))
                    if let space = current.firstIndex(of: " ") { current = String(current[space...]).trimmingCharacters(in: .whitespaces) }
                }
                current += (current.isEmpty ? "" : " ") + sentence
            }
            if !current.isEmpty { output.append(ParsedSection(text: current, page: section.page, heading: section.heading)) }
        }
        return output.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
}

/// Knowledge base management, ingestion and hybrid (vector + BM25) retrieval with citations.
public struct KnowledgeService: Sendable {
    public static let defaultEmbeddingModel = "qwen3-embedding:0.6b"

    let database: Database
    let vectors: VectorStore
    let ollama: OllamaClient
    private let log = Log("rag")

    public init(database: Database, vectors: VectorStore, ollama: OllamaClient) {
        self.database = database
        self.vectors = vectors
        self.ollama = ollama
    }

    // MARK: Knowledge bases

    public func createKnowledgeBase(name: String, description: String = "", embeddingModel: String = defaultEmbeddingModel) async throws -> KnowledgeBase {
        let kb = KnowledgeBase(id: UUID(), name: name, description: description, createdAt: Date(),
                               embeddingModel: embeddingModel, documentCount: 0, chunkCount: 0)
        try await database.execute("INSERT INTO knowledge_bases (id, name, description, created_at, embedding_model) VALUES (?, ?, ?, ?, ?)",
                                   [.text(kb.id.uuidString), .text(name), .text(description), SQLiteValue(kb.createdAt), .text(embeddingModel)])
        return kb
    }

    public func knowledgeBases() async throws -> [KnowledgeBase] {
        try await database.query(
            """
            SELECT k.*, (SELECT COUNT(*) FROM kb_documents d WHERE d.kb_id = k.id) AS doc_count,
                   (SELECT COUNT(*) FROM kb_chunks c WHERE c.kb_id = k.id) AS chunk_count
            FROM knowledge_bases k ORDER BY k.name
            """).compactMap { row in
            guard let id = row.string("id").flatMap(UUID.init(uuidString:)) else { return nil }
            return KnowledgeBase(id: id, name: row.string("name") ?? "", description: row.string("description") ?? "",
                                 createdAt: row.date("created_at") ?? .distantPast,
                                 embeddingModel: row.string("embedding_model") ?? Self.defaultEmbeddingModel,
                                 documentCount: row.int("doc_count") ?? 0, chunkCount: row.int("chunk_count") ?? 0)
        }
    }

    public func deleteKnowledgeBase(_ kb: KnowledgeBase) async throws {
        try await vectors.deleteCollection(kb.collection)
        try await database.execute("DELETE FROM knowledge_bases WHERE id = ?", [.text(kb.id.uuidString)])
    }

    public func documents(in kb: KnowledgeBase) async throws -> [KnowledgeDocument] {
        try await database.query("SELECT * FROM kb_documents WHERE kb_id = ? ORDER BY title", [.text(kb.id.uuidString)])
            .compactMap(Self.document)
    }

    static func document(_ row: SQLiteRow) -> KnowledgeDocument? {
        guard let id = row.string("id").flatMap(UUID.init(uuidString:)),
              let kb = row.string("kb_id").flatMap(UUID.init(uuidString:)) else { return nil }
        return KnowledgeDocument(id: id, knowledgeBaseID: kb, title: row.string("title") ?? "", path: row.string("path") ?? "",
                                 status: KnowledgeDocument.Status(rawValue: row.string("status") ?? "") ?? .failed,
                                 error: row.string("error"), chunkCount: row.int("chunk_count") ?? 0, pageCount: row.int("page_count"),
                                 usedOCR: row.int("used_ocr") == 1, ingestedAt: row.date("ingested_at") ?? .distantPast,
                                 fileHash: row.string("file_hash") ?? "")
    }

    // MARK: Ingestion

    /// Imports files and folders (recursively). Unchanged files (same SHA-256) are skipped.
    public func ingest(_ urls: [URL], into kb: KnowledgeBase, progress: @Sendable (IngestProgress) async -> Void = { _ in }) async throws -> [KnowledgeDocument] {
        let files = Self.expand(urls)
        var results: [KnowledgeDocument] = []
        for (index, file) in files.enumerated() {
            await progress(IngestProgress(file: file.lastPathComponent, completed: index, total: files.count))
            try Task.checkCancellation()
            results.append(try await ingestFile(file, into: kb))
        }
        await progress(IngestProgress(file: "", completed: files.count, total: files.count))
        return results
    }

    /// Resolves symlinks (e.g. /var → /private/var) so one file always has one path.
    static func canonical(_ url: URL) -> URL { url.resolvingSymlinksInPath().standardizedFileURL }

    static func expand(_ urls: [URL]) -> [URL] {
        var files: [URL] = []
        for url in urls.map(canonical) {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
                while let f = e?.nextObject() as? URL {
                    if DocumentParser.supportedExtensions.contains(f.pathExtension.lowercased()) { files.append(canonical(f)) }
                }
            } else if DocumentParser.supportedExtensions.contains(url.pathExtension.lowercased()) {
                files.append(url)
            }
        }
        return files.sorted { $0.path < $1.path }
    }

    public func ingestFile(_ fileURL: URL, into kb: KnowledgeBase) async throws -> KnowledgeDocument {
        let url = Self.canonical(fileURL)
        let data = try Data(contentsOf: url)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if let existing = try await database.query("SELECT * FROM kb_documents WHERE kb_id = ? AND path = ?",
                                                   [.text(kb.id.uuidString), .text(url.path)]).first.flatMap(Self.document) {
            if existing.fileHash == hash, existing.status == .indexed { return existing }
            try await removeDocument(existing, in: kb)
        }
        let docID = UUID()
        var doc = KnowledgeDocument(id: docID, knowledgeBaseID: kb.id, title: url.deletingPathExtension().lastPathComponent,
                                    path: url.path, status: .indexing, error: nil, chunkCount: 0, pageCount: nil,
                                    usedOCR: false, ingestedAt: Date(), fileHash: hash)
        try await saveDocument(doc)
        do {
            let parsed = try await Task.detached { try DocumentParser.parse(url) }.value
            let chunks = TextChunker.chunks(parsed.sections)
            guard !chunks.isEmpty else { throw DocumentParseError.unreadable("no text found") }
            doc.title = parsed.title
            doc.pageCount = parsed.pageCount
            doc.usedOCR = parsed.usedOCR

            var stored: [(id: String, text: String)] = []
            try await database.transaction { db in
                for (ordinal, chunk) in chunks.enumerated() {
                    let id = UUID().uuidString.lowercased()
                    try db.execute("INSERT INTO kb_chunks (id, kb_id, doc_id, ordinal, text, page, heading) VALUES (?, ?, ?, ?, ?, ?, ?)",
                                   [.text(id), .text(kb.id.uuidString), .text(docID.uuidString), .integer(Int64(ordinal)),
                                    .text(chunk.text), SQLiteValue(chunk.page), SQLiteValue(chunk.heading)])
                }
            }
            stored = try await database.query("SELECT id, text, heading FROM kb_chunks WHERE doc_id = ? ORDER BY ordinal",
                                              [.text(docID.uuidString)]).map { row in
                let heading = row.string("heading").map { "\($0)\n" } ?? ""
                return (row.string("id") ?? "", "\(parsed.title)\n\(heading)\(row.string("text") ?? "")")
            }
            for batch in stride(from: 0, to: stored.count, by: 16) {
                let slice = Array(stored[batch..<min(batch + 16, stored.count)])
                let vectors = try await ollama.embed(model: kb.embeddingModel, inputs: slice.map(\.text))
                guard let dim = vectors.first?.count else { continue }
                try await self.vectors.ensureCollection(kb.collection, dimension: dim)
                try await self.vectors.upsert(kb.collection, points: zip(slice, vectors).map {
                    (id: $0.0.id, vector: $0.1, payload: ["doc_id": docID.uuidString])
                })
            }
            doc.chunkCount = chunks.count
            doc.status = .indexed
            log.info("indexed \(url.lastPathComponent): chunks=\(chunks.count) ocr=\(parsed.usedOCR)")
        } catch {
            doc.status = .failed
            doc.error = error.localizedDescription
            log.warning("ingest failed \(url.lastPathComponent): \(error.localizedDescription)")
        }
        try await saveDocument(doc)
        return doc
    }

    private func saveDocument(_ d: KnowledgeDocument) async throws {
        try await database.execute(
            """
            INSERT INTO kb_documents (id, kb_id, title, path, status, error, chunk_count, page_count, used_ocr, ingested_at, file_hash)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET title = excluded.title, status = excluded.status, error = excluded.error,
              chunk_count = excluded.chunk_count, page_count = excluded.page_count, used_ocr = excluded.used_ocr
            """,
            [.text(d.id.uuidString), .text(d.knowledgeBaseID.uuidString), .text(d.title), .text(d.path), .text(d.status.rawValue),
             SQLiteValue(d.error), .integer(Int64(d.chunkCount)), SQLiteValue(d.pageCount), SQLiteValue(d.usedOCR),
             SQLiteValue(d.ingestedAt), .text(d.fileHash)])
    }

    public func removeDocument(_ d: KnowledgeDocument, in kb: KnowledgeBase) async throws {
        try await vectors.deletePoints(kb.collection, documentID: d.id.uuidString)
        try await database.execute("DELETE FROM kb_documents WHERE id = ?", [.text(d.id.uuidString)])
    }

    // MARK: Website pages

    /// Indexes one website page (or downloaded file) as a document of `kb`: chunks in SQLite (FTS)
    /// and vectors (same SQLite database) with full source metadata. Replaces the previous version of the page.
    public func indexWebDocument(kb: KnowledgeBase, replacing previous: UUID?, title: String, url: String, contentHash: String,
                                 chunks: [WebChunk], metadata: [String: String]) async throws -> (documentID: UUID, chunkCount: Int) {
        guard !chunks.isEmpty else { throw DocumentParseError.unreadable("no content") }
        if let previous { try await removeDocument(id: previous, collection: kb.collection) }
        let docID = UUID()
        let doc = KnowledgeDocument(id: docID, knowledgeBaseID: kb.id, title: title, path: url, status: .indexing, error: nil,
                                    chunkCount: chunks.count, pageCount: nil, usedOCR: false, ingestedAt: Date(), fileHash: contentHash)
        try await saveDocument(doc)
        var stored: [(id: String, embedText: String, chunk: WebChunk, index: Int)] = []
        try await database.transaction { db in
            for (ordinal, chunk) in chunks.enumerated() {
                let id = UUID().uuidString.lowercased()
                _ = try db.execute("INSERT INTO kb_chunks (id, kb_id, doc_id, ordinal, text, page, heading) VALUES (?, ?, ?, ?, ?, NULL, ?)",
                                   [.text(id), .text(kb.id.uuidString), .text(docID.uuidString), .integer(Int64(ordinal)), .text(chunk.text),
                                    SQLiteValue(chunk.headingPath)])
            }
        }
        let ids = try await database.query("SELECT id, ordinal FROM kb_chunks WHERE doc_id = ? ORDER BY ordinal", [.text(docID.uuidString)])
        for row in ids {
            guard let id = row.string("id"), let ordinal = row.int("ordinal"), chunks.indices.contains(ordinal) else { continue }
            let c = chunks[ordinal]
            stored.append((id, "\(title)\n\(c.headingPath.map { "\($0)\n" } ?? "")\(c.text)", c, ordinal))
        }
        do {
            for batch in stride(from: 0, to: stored.count, by: 16) {
                let slice = Array(stored[batch..<min(batch + 16, stored.count)])
                let vectors = try await ollama.embed(model: kb.embeddingModel, inputs: slice.map(\.embedText))
                guard let dim = vectors.first?.count else { continue }
                try await self.vectors.ensureCollection(kb.collection, dimension: dim)
                try await self.vectors.upsert(kb.collection, points: zip(slice, vectors).map { item, vector in
                    var payload = metadata
                    payload["doc_id"] = docID.uuidString
                    payload["page_id"] = docID.uuidString
                    payload["chunk_index"] = String(item.index)
                    payload["section_heading"] = item.chunk.sectionHeading ?? ""
                    payload["parent_section"] = item.chunk.parentSection ?? ""
                    payload["chunk_kind"] = item.chunk.kind.rawValue
                    payload["content_hash"] = contentHash
                    return (id: item.id, vector: vector, payload: payload)
                })
            }
        } catch {
            try? await removeDocument(id: docID, collection: kb.collection)
            throw error
        }
        var indexed = doc
        indexed.status = .indexed
        try await saveDocument(indexed)
        return (docID, chunks.count)
    }

    public func removeDocument(id: UUID, collection: String) async throws {
        try await vectors.deletePoints(collection, documentID: id.uuidString)
        try await database.execute("DELETE FROM kb_documents WHERE id = ?", [.text(id.uuidString)])
    }

    /// Embeds every chunk that has no vector yet (after the move to SQLite vectors, or after an
    /// interrupted indexing run). Returns the number of chunks embedded.
    @discardableResult
    public func rebuildMissingVectors(batchSize: Int = 32, progress: @Sendable (Int, Int) async -> Void = { _, _ in }) async throws -> Int {
        let missing = try await database.query(
            """
            SELECT c.id, c.text, c.heading, c.doc_id, d.title, k.embedding_model, 'kb_' || lower(replace(k.id, '-', '')) AS collection
            FROM kb_chunks c JOIN kb_documents d ON d.id = c.doc_id JOIN knowledge_bases k ON k.id = c.kb_id
            LEFT JOIN vectors v ON v.collection = 'kb_' || lower(replace(k.id, '-', '')) AND v.id = c.id
            WHERE v.id IS NULL ORDER BY c.kb_id, c.doc_id, c.ordinal
            """)
        guard !missing.isEmpty else { return 0 }
        log.info("rebuilding \(missing.count) missing vectors")
        var done = 0
        let groups = Dictionary(grouping: missing) { "\($0.string("collection") ?? "")|\($0.string("embedding_model") ?? Self.defaultEmbeddingModel)" }
        for (key, rows) in groups {
            let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            for start in stride(from: 0, to: rows.count, by: batchSize) {
                let slice = Array(rows[start..<min(start + batchSize, rows.count)])
                let inputs = slice.map { r in "\(r.string("title") ?? "")\n\(r.string("heading").map { "\($0)\n" } ?? "")\(r.string("text") ?? "")" }
                let embeddings = try await ollama.embed(model: parts[1], inputs: inputs)
                try await vectors.upsert(parts[0], points: zip(slice, embeddings).compactMap { r, v in
                    guard let id = r.string("id") else { return nil }
                    return (id: id, vector: v, payload: ["doc_id": r.string("doc_id") ?? ""])
                })
                done += slice.count
                await progress(done, missing.count)
            }
        }
        return done
    }

    public func knowledgeBase(_ id: UUID) async throws -> KnowledgeBase? {
        try await knowledgeBases().first { $0.id == id }
    }

    /// Re-parses and re-embeds every document of the knowledge base.
    public func reindex(_ kb: KnowledgeBase, progress: @Sendable (IngestProgress) async -> Void = { _ in }) async throws {
        // Website pages are kept (they are refreshed by synchronising the website); files are re-read.
        let docs = try await documents(in: kb).filter { !($0.path.hasPrefix("http://") || $0.path.hasPrefix("https://")) }
        for d in docs { try await removeDocument(id: d.id, collection: kb.collection) }
        _ = try await ingest(docs.map { URL(fileURLWithPath: $0.path) }, into: kb, progress: progress)
    }

    // MARK: Retrieval

    /// Hybrid retrieval: vector similarity (SQLite vector table) fused with BM25 keyword search (SQLite FTS5)
    /// using reciprocal rank fusion.
    /// - Parameter weights: per knowledge base trust weight (e.g. a website marked low trust).
    public func search(_ query: String, in kbs: [KnowledgeBase], limit: Int = 6, weights: [UUID: Double] = [:]) async throws -> [RetrievedPassage] {
        guard !kbs.isEmpty, !query.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        var fused: [String: Double] = [:]
        let k = 60.0
        var embeddings: [String: [Double]] = [:]
        for kb in kbs where kb.chunkCount > 0 {
            if embeddings[kb.embeddingModel] == nil { embeddings[kb.embeddingModel] = try await ollama.embed(model: kb.embeddingModel, inputs: [query]).first }
            if let vector = embeddings[kb.embeddingModel] {
                let w = weights[kb.id] ?? 1
                for (rank, hit) in try await vectors.search(kb.collection, vector: vector, limit: limit * 3).enumerated() {
                    fused[hit.id, default: 0] += w / (k + Double(rank + 1))
                }
            }
        }
        let ids = kbs.map { "'\($0.id.uuidString)'" }.joined(separator: ",")
        let terms = try await keywordTerms(query, kbIDs: ids)
        if !terms.isEmpty {
            let rows = try await database.query(
                """
                SELECT c.id, c.kb_id FROM kb_chunks_fts f JOIN kb_chunks c ON c.rowid = f.rowid
                WHERE kb_chunks_fts MATCH ? AND c.kb_id IN (\(ids)) ORDER BY rank LIMIT ?
                """, [.text(terms.joined(separator: " OR ")), .integer(Int64(limit * 3))])
            for (rank, row) in rows.enumerated() {
                let w = row.string("kb_id").flatMap(UUID.init(uuidString:)).flatMap { weights[$0] } ?? 1
                if let id = row.string("id") { fused[id, default: 0] += w / (k + Double(rank + 1)) }
            }
        }
        let ranked = fused.sorted { $0.value > $1.value }.prefix(limit * 4)
        guard !ranked.isEmpty else { return [] }
        let placeholders = ranked.map { _ in "?" }.joined(separator: ",")
        let rows = try await database.query(
            """
            SELECT c.id, c.text, c.page, c.heading, c.doc_id, d.title, d.path, d.ingested_at, k.name AS kb_name
            FROM kb_chunks c JOIN kb_documents d ON d.id = c.doc_id JOIN knowledge_bases k ON k.id = c.kb_id
            WHERE c.id IN (\(placeholders))
            """, ranked.map { .text($0.key) })
        let byID = Dictionary(uniqueKeysWithValues: rows.compactMap { r in r.string("id").map { ($0, r) } })
        // Diversity: at most two passages per document, so one long page (e.g. an FAQ) cannot fill every slot.
        var perDocument: [String: Int] = [:]
        var top: [(key: String, value: Double)] = []
        for item in ranked {
            guard let doc = byID[item.key]?.string("doc_id"), perDocument[doc, default: 0] < 2 else { continue }
            perDocument[doc, default: 0] += 1
            top.append(item)
            if top.count == limit { break }
        }
        return top.compactMap { id, score in
            guard let r = byID[id], let doc = r.string("doc_id").flatMap(UUID.init(uuidString:)) else { return nil }
            return RetrievedPassage(id: id, documentID: doc, documentTitle: r.string("title") ?? "", path: r.string("path") ?? "",
                                    knowledgeBase: r.string("kb_name") ?? "", page: r.int("page"), heading: r.string("heading"),
                                    text: r.string("text") ?? "", score: score, indexedAt: r.date("ingested_at"))
        }
    }

    static let stopwords: Set<String> = [
        "the", "and", "for", "are", "was", "were", "what", "which", "who", "whom", "whose", "when", "where", "why", "how", "does", "did", "doing",
        "have", "has", "had", "can", "could", "would", "should", "will", "shall", "may", "might", "must", "about", "tell", "please", "you",
        "your", "our", "their", "they", "them", "this", "that", "these", "those", "there", "here", "with", "from", "into", "onto", "any", "all",
        "some", "more", "most", "much", "many", "give", "show", "explain", "describe", "know", "need", "want", "like", "also", "just", "than",
        "then", "its", "it's", "not", "but", "out", "get", "got", "let", "lets", "let's", "is", "it", "of", "to", "in", "on", "at", "by", "an",
        "be", "do", "so", "if", "or", "me", "my", "we", "us", "offer", "offers", "provide", "provides", "available", "information", "details",
    ]

    /// Keyword terms for full-text search: no filler words, and no terms that occur in most
    /// passages (e.g. the organisation's own name on every page of its website).
    func keywordTerms(_ query: String, kbIDs: String) async throws -> [String] {
        let words = query.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        let candidates = Array(NSOrderedSet(array: words.filter { $0.count > 2 && !Self.stopwords.contains($0.lowercased()) })) as? [String] ?? []
        guard !candidates.isEmpty else { return [] }
        let total = try await database.query("SELECT COUNT(*) AS n FROM kb_chunks WHERE kb_id IN (\(kbIDs))").first?.int("n") ?? 0
        guard total >= 20 else { return candidates.map { "\"\($0)\"" } }
        var kept: [String] = []
        var common: [String] = []
        for term in candidates.prefix(12) {
            let n = try await database.query(
                "SELECT COUNT(*) AS n FROM kb_chunks_fts f JOIN kb_chunks c ON c.rowid = f.rowid WHERE kb_chunks_fts MATCH ? AND c.kb_id IN (\(kbIDs))",
                [.text("\"\(term)\"")]).first?.int("n") ?? 0
            if Double(n) / Double(total) > 0.3 { common.append(term) } else if n > 0 { kept.append(term) }
        }
        // If every term is common, keep them (better than no keyword signal at all).
        return (kept.isEmpty ? common : kept).map { "\"\($0)\"" }
    }

    /// Formats passages as numbered evidence for a prompt.
    public static func evidenceBlock(_ passages: [RetrievedPassage]) -> String {
        passages.enumerated().map { "[\($0.offset + 1)] (\($0.element.citation))\n\($0.element.text)" }.joined(separator: "\n\n")
    }

    /// Answers strictly from retrieved passages with numbered citations. Citation numbers that do
    /// not correspond to a retrieved passage are removed, so sources are never invented.
    public func answer(_ question: String, in kbs: [KnowledgeBase], model: String, thinking: Bool?) async throws -> GroundedAnswer {
        let passages = try await search(question, in: kbs)
        guard !passages.isEmpty else {
            return GroundedAnswer(text: "I could not find anything relevant in the selected knowledge bases.",
                                  citations: [], retrieved: [], insufficientEvidence: true)
        }
        let system = ChatService.systemPrompt + """

        Answer ONLY from the numbered sources below. Cite every claim with its source number in square brackets, e.g. [2].
        If the sources do not answer the question, say "The documents do not contain this information" and state what is missing.
        Do not mention sources that are not listed.
        """
        let request = ChatRequest(model: model, messages: [
            ChatMessage(role: .system, content: system),
            ChatMessage(role: .user, content: "Sources:\n\(Self.evidenceBlock(passages))\n\nQuestion: \(question)"),
        ], think: thinking, options: GenerationOptions(temperature: 0.1, numCtx: GenerationOptions.sharedContext), keepAlive: "30m")
        let raw = (try await ollama.chat(request).message?.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let (text, numbers) = Self.validateCitations(raw, sourceCount: passages.count)
        let insufficient = text.localizedCaseInsensitiveContains("do not contain") || numbers.isEmpty
        return GroundedAnswer(text: text, citations: numbers.map { ($0, passages[$0 - 1]) }, retrieved: passages,
                              insufficientEvidence: insufficient)
    }

    static func validateCitations(_ text: String, sourceCount: Int) -> (String, [Int]) {
        var used: [Int] = []
        let regex = try! NSRegularExpression(pattern: #"\[(\d+)\]"#)
        var result = text
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let r = Range(match.range(at: 1), in: text), let n = Int(text[r]), let full = Range(match.range, in: result) else { continue }
            if (1...max(sourceCount, 1)).contains(n), sourceCount > 0 {
                if !used.contains(n) { used.append(n) }
            } else {
                result.removeSubrange(full)
            }
        }
        return (result, used.sorted())
    }
}
