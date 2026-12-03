import Accelerate
import Foundation

public struct VectorHit: Sendable, Equatable {
    public let id: String
    public let score: Double
}

/// Vector index stored in MeetMind's single SQLite database (table `vectors`). Embeddings are
/// unit-normalised Float32 BLOBs; search computes cosine similarity for every vector of a
/// collection with Accelerate (exact, no approximation), using an in-memory copy per collection
/// that is refreshed after writes. Fast for the scale of a personal knowledge base (hundreds of
/// thousands of chunks), with one file to back up and no separate server process.
public actor VectorStore {
    let database: Database
    private struct Matrix { let ids: [String]; let values: [Float]; let dimension: Int }
    private var cache: [String: Matrix] = [:]

    public init(database: Database) { self.database = database }

    /// Kept for API compatibility with earlier versions (nothing to start).
    public func start() async throws {}
    public func stop() {}
    public var isRunning: Bool { true }

    public func ensureCollection(_ name: String, dimension: Int) async throws {}

    public func deleteCollection(_ name: String) async throws {
        try await database.execute("DELETE FROM vectors WHERE collection = ?", [.text(name)])
        cache[name] = nil
    }

    /// `payload["doc_id"]` groups points for `deletePoints` (document, page or meeting ID).
    public func upsert(_ collection: String, points: [(id: String, vector: [Double], payload: [String: String])]) async throws {
        guard !points.isEmpty else { return }
        let rows: [[SQLiteValue]] = points.map { p in
            let payload = (try? JSONSerialization.data(withJSONObject: p.payload)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            return [.text(collection), .text(p.id), SQLiteValue(p.payload["doc_id"]), .integer(Int64(p.vector.count)),
                    .blob(Self.encode(p.vector)), .text(payload)]
        }
        try await database.transaction { db in
            for row in rows {
                _ = try db.execute("INSERT OR REPLACE INTO vectors (collection, id, doc_id, dimension, vector, payload_json) VALUES (?, ?, ?, ?, ?, ?)", row)
            }
        }
        cache[collection] = nil
    }

    public func deletePoints(_ collection: String, documentID: String) async throws {
        try await database.execute("DELETE FROM vectors WHERE collection = ? AND doc_id = ?", [.text(collection), .text(documentID)])
        cache[collection] = nil
    }

    public func count(_ collection: String) async throws -> Int {
        try await database.query("SELECT COUNT(*) AS n FROM vectors WHERE collection = ?", [.text(collection)]).first?.int("n") ?? 0
    }

    public func search(_ collection: String, vector: [Double], limit: Int) async throws -> [VectorHit] {
        guard limit > 0, !vector.isEmpty else { return [] }
        let matrix = try await load(collection, dimension: vector.count)
        let n = matrix.ids.count
        guard n > 0 else { return [] }
        var query = vector.map(Float.init)
        Self.normalize(&query)
        var scores = [Float](repeating: 0, count: n)
        // scores (n×1) = values (n×d) · query (d×1)
        matrix.values.withUnsafeBufferPointer { a in
            query.withUnsafeBufferPointer { b in
                scores.withUnsafeMutableBufferPointer { c in
                    vDSP_mmul(a.baseAddress!, 1, b.baseAddress!, 1, c.baseAddress!, 1, vDSP_Length(n), 1, vDSP_Length(matrix.dimension))
                }
            }
        }
        let k = min(limit, n)
        let top = scores.indices.sorted { scores[$0] > scores[$1] }.prefix(k)
        return top.map { VectorHit(id: matrix.ids[$0], score: Double(scores[$0])) }
    }

    private func load(_ collection: String, dimension: Int) async throws -> Matrix {
        if let m = cache[collection], m.dimension == dimension { return m }
        let rows = try await database.query("SELECT id, vector FROM vectors WHERE collection = ? AND dimension = ?",
                                            [.text(collection), .integer(Int64(dimension))])
        var ids: [String] = []
        var values: [Float] = []
        ids.reserveCapacity(rows.count)
        values.reserveCapacity(rows.count * dimension)
        for row in rows {
            guard let id = row.string("id"), let blob = row.data("vector"), blob.count == dimension * 4 else { continue }
            ids.append(id)
            blob.withUnsafeBytes { values.append(contentsOf: $0.bindMemory(to: Float.self)) }
        }
        let m = Matrix(ids: ids, values: values, dimension: dimension)
        cache[collection] = m
        return m
    }

    static func encode(_ vector: [Double]) -> Data {
        var v = vector.map(Float.init)
        normalize(&v)
        return v.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    static func normalize(_ v: inout [Float]) {
        var norm: Float = 0
        vDSP_svesq(v, 1, &norm, vDSP_Length(v.count))
        norm = sqrt(norm)
        guard norm > 0 else { return }
        var scale = 1 / norm
        vDSP_vsmul(v, 1, &scale, &v, 1, vDSP_Length(v.count))
    }
}
