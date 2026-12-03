import Foundation

/// HTTP client for the local Ollama runtime (https://github.com/ollama/ollama/blob/main/docs/api.md).
public struct OllamaClient: Sendable {
    public static let defaultURL = URL(string: "http://127.0.0.1:11434")!

    public let baseURL: URL
    /// Idle timeout for each request (for streams: max time between received bytes).
    public let requestTimeout: TimeInterval
    private let session: URLSession
    private let log = Log("ollama")

    public init(baseURL: URL = OllamaClient.defaultURL, requestTimeout: TimeInterval = 300, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.requestTimeout = requestTimeout
        self.session = session
    }

    // MARK: - Discovery

    public func version() async throws -> String {
        struct R: Decodable { var version: String }
        let r: R = try await get("api/version", timeout: 5)
        return r.version
    }

    public func listModels() async throws -> [OllamaModel] {
        let r: OllamaTagsResponse = try await get("api/tags", timeout: 10)
        return r.models.sorted { $0.name < $1.name }
    }

    public func show(_ model: String) async throws -> OllamaShowResponse {
        struct Body: Encodable, Sendable { var model: String }
        return try await post("api/show", body: Body(model: model), timeout: 30, model: model)
    }

    public func runningModels() async throws -> [RunningModel] {
        let r: OllamaPSResponse = try await get("api/ps", timeout: 10)
        return r.models
    }

    // MARK: - Model management

    public func pull(_ model: String) -> AsyncThrowingStream<PullProgress, Error> {
        struct Body: Encodable, Sendable { var model: String; var stream = true }
        log.info("pull requested: \(model)")
        return stream("api/pull", body: Body(model: model), model: model)
    }

    public func delete(_ model: String) async throws {
        struct Body: Encodable, Sendable { var model: String }
        log.notice("delete requested: \(model)")
        _ = try await send("api/delete", method: "DELETE", body: Body(model: model), timeout: 30, model: model)
    }

    /// Frees the model's memory immediately (`keep_alive: 0`).
    public func unload(_ model: String) async throws {
        struct Body: Encodable, Sendable { var model: String; var keep_alive = 0; var stream = false }
        _ = try await send("api/generate", method: "POST", body: Body(model: model), timeout: 30, model: model)
        log.info("unloaded \(model)")
    }

    // MARK: - Inference

    public func chatStream(_ request: ChatRequest) -> AsyncThrowingStream<ChatResponseChunk, Error> {
        var request = request
        request.stream = true
        return stream("api/chat", body: request, model: request.model)
    }

    public func chat(_ request: ChatRequest) async throws -> ChatResponseChunk {
        var request = request
        request.stream = false
        return try await post("api/chat", body: request, timeout: requestTimeout, model: request.model)
    }

    public func embed(model: String, inputs: [String]) async throws -> [[Double]] {
        struct Body: Encodable, Sendable { var model: String; var input: [String] }
        struct R: Decodable { var embeddings: [[Double]] }
        let r: R = try await post("api/embed", body: Body(model: model, input: inputs), timeout: requestTimeout, model: model)
        return r.embeddings
    }

    // MARK: - Transport

    private func makeRequest(_ path: String, method: String, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent(path), timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }

    private func get<R: Decodable>(_ path: String, timeout: TimeInterval) async throws -> R {
        let data = try await send(path, method: "GET", body: Optional<String>.none, timeout: timeout, model: nil)
        return try decode(R.self, data)
    }

    private func post<B: Encodable & Sendable, R: Decodable>(_ path: String, body: B, timeout: TimeInterval, model: String?) async throws -> R {
        let data = try await send(path, method: "POST", body: body, timeout: timeout, model: model)
        return try decode(R.self, data)
    }

    private func send<B: Encodable & Sendable>(_ path: String, method: String, body: B?, timeout: TimeInterval, model: String?) async throws -> Data {
        var request = makeRequest(path, method: method, timeout: timeout)
        if let body { request.httpBody = try JSONEncoder().encode(body) }
        do {
            let (data, response) = try await session.data(for: request)
            try check(response, body: data, model: model)
            return data
        } catch {
            throw mapError(error)
        }
    }

    private func stream<B: Encodable & Sendable, C: Decodable & Sendable>(_ path: String, body: B, model: String?) -> AsyncThrowingStream<C, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var request = makeRequest(path, method: "POST", timeout: requestTimeout)
                    request.httpBody = try JSONEncoder().encode(body)
                    let (bytes, response) = try await session.bytes(for: request)
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        var data = Data()
                        for try await byte in bytes {
                            data.append(byte)
                            if data.count > 65_536 { break }
                        }
                        try check(response, body: data, model: model)
                    }
                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        guard !line.isEmpty else { continue }
                        let data = Data(line.utf8)
                        if let message = Self.errorMessage(in: data) { throw OllamaError.server(message) }
                        continuation.yield(try decode(C.self, data))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: mapError(error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func check(_ response: URLResponse, body: Data, model: String?) throws {
        guard let http = response as? HTTPURLResponse else { throw OllamaError.decoding("non-HTTP response") }
        guard !(200..<300).contains(http.statusCode) else { return }
        let message = Self.errorMessage(in: body) ?? String(decoding: body.prefix(500), as: UTF8.self)
        if http.statusCode == 404, let model, message.localizedCaseInsensitiveContains("not found") {
            throw OllamaError.modelNotFound(model)
        }
        throw OllamaError.http(status: http.statusCode, message: message)
    }

    private static func errorMessage(in data: Data) -> String? {
        struct E: Decodable { var error: String? }
        return (try? JSONDecoder().decode(E.self, from: data))?.error
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw OllamaError.decoding(String(describing: error))
        }
    }

    private func mapError(_ error: Error) -> Error {
        if error is OllamaError { return error }
        if error is CancellationError { return OllamaError.cancelled }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled: return OllamaError.cancelled
            case .timedOut: return OllamaError.timeout
            case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet:
                return OllamaError.unreachable(baseURL.absoluteString)
            default: return error
            }
        }
        return error
    }
}
