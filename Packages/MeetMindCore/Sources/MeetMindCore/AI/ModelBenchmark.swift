import Foundation

public struct BenchmarkResult: Sendable, Identifiable, Hashable {
    public var id: Int
    public var model: String
    public var measuredAt: Date
    public var loadMs: Double?
    public var promptTokens: Int?
    public var outputTokens: Int?
    public var tokensPerSecond: Double?
    public var totalMs: Double?
    /// Resident size reported by `/api/ps` after the run.
    public var residentBytes: Int64?
    public var vramBytes: Int64?
    public var contextTokens: Int
}

/// Measures real load time, throughput and resident memory of a model on this Mac.
public struct ModelBenchmark: Sendable {
    public static let prompt = "In exactly five bullet points, list common causes of failed mobile banking transactions."

    let client: OllamaClient
    let database: Database

    public init(client: OllamaClient, database: Database) {
        self.client = client
        self.database = database
    }

    public func run(model: String, contextTokens: Int, supportsThinking: Bool) async throws -> BenchmarkResult {
        let request = ChatRequest(model: model, messages: [ChatMessage(role: .user, content: Self.prompt)],
                                  stream: false, think: supportsThinking ? false : nil,
                                  options: GenerationOptions(temperature: 0, numCtx: contextTokens, seed: 42, numPredict: 160))
        let response = try await client.chat(request)
        let metrics = response.metrics
        let running = try? await client.runningModels().first { $0.name == model }
        let now = Date()
        try await database.execute(
            """
            INSERT INTO model_benchmarks (model, measured_at, load_ms, prompt_tokens, output_tokens,
                tokens_per_second, total_ms, resident_bytes, vram_bytes, context_tokens)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [.text(model), SQLiteValue(now), SQLiteValue(metrics?.loadMs), SQLiteValue(metrics?.promptTokens),
             SQLiteValue(metrics?.outputTokens), SQLiteValue(metrics?.tokensPerSecond), SQLiteValue(metrics?.totalMs),
             running.map { .integer($0.size) } ?? .null, running?.sizeVRAM.map { .integer($0) } ?? .null,
             .integer(Int64(contextTokens))])
        let id = Int(await database.lastInsertRowID)
        return BenchmarkResult(id: id, model: model, measuredAt: now, loadMs: metrics?.loadMs,
                               promptTokens: metrics?.promptTokens, outputTokens: metrics?.outputTokens,
                               tokensPerSecond: metrics?.tokensPerSecond, totalMs: metrics?.totalMs,
                               residentBytes: running?.size, vramBytes: running?.sizeVRAM, contextTokens: contextTokens)
    }

    public func history(limit: Int = 50) async throws -> [BenchmarkResult] {
        try await database.query("SELECT * FROM model_benchmarks ORDER BY measured_at DESC LIMIT ?", [.integer(Int64(limit))])
            .map { row in
                BenchmarkResult(id: row.int("id") ?? 0, model: row.string("model") ?? "",
                                measuredAt: row.date("measured_at") ?? .distantPast, loadMs: row.double("load_ms"),
                                promptTokens: row.int("prompt_tokens"), outputTokens: row.int("output_tokens"),
                                tokensPerSecond: row.double("tokens_per_second"), totalMs: row.double("total_ms"),
                                residentBytes: row.int("resident_bytes").map(Int64.init),
                                vramBytes: row.int("vram_bytes").map(Int64.init),
                                contextTokens: row.int("context_tokens") ?? 0)
            }
    }
}
