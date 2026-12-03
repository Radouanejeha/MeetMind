import Foundation

/// JSON value used for heterogeneous payloads (Ollama `model_info`, analytics worker I/O).
public enum JSONValue: Codable, Sendable, Hashable {
    case string(String), number(Double), bool(Bool), array([JSONValue]), object([String: JSONValue]), null

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .number(let n): try c.encode(n)
        case .bool(let b): try c.encode(b)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        case .null: try c.encodeNil()
        }
    }

    public var intValue: Int? {
        if case .number(let n) = self { return Int(n) }
        return nil
    }

    public var doubleValue: Double? {
        if case .number(let n) = self { return n }
        return nil
    }

    public var stringValue: String? {
        switch self {
        case .string(let s): s
        case .number(let n): n.rounded() == n && abs(n) < 1e15 ? String(Int(n)) : String(n)
        case .bool(let b): String(b)
        default: nil
        }
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var arrayValue: [JSONValue] {
        if case .array(let a) = self { return a }
        return []
    }

    public var objectValue: [String: JSONValue] {
        if case .object(let o) = self { return o }
        return [:]
    }

    public var isNull: Bool { self == .null }

    public subscript(key: String) -> JSONValue {
        if case .object(let o) = self { return o[key] ?? .null }
        return .null
    }

    public subscript(index: Int) -> JSONValue {
        if case .array(let a) = self, a.indices.contains(index) { return a[index] }
        return .null
    }

    public func encoded() throws -> Data { try JSONEncoder().encode(self) }

    public static func decode(_ data: Data) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: data) }

    /// Compact JSON text (for prompts and storage).
    public var jsonString: String { (try? encoded()).map { String(decoding: $0, as: UTF8.self) } ?? "null" }
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral,
    ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral, ExpressibleByNilLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(floatLiteral value: Double) { self = .number(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) { self = .object(Dictionary(elements, uniquingKeysWith: { _, b in b })) }
    public init(nilLiteral: ()) { self = .null }
    public init(_ strings: [String]) { self = .array(strings.map { .string($0) }) }
    public init(_ string: String?) { self = string.map { .string($0) } ?? .null }
}

public struct OllamaModelDetails: Codable, Sendable, Hashable {
    public var format: String?
    public var family: String?
    public var families: [String]?
    public var parameterSize: String?
    public var quantizationLevel: String?

    enum CodingKeys: String, CodingKey {
        case format, family, families
        case parameterSize = "parameter_size"
        case quantizationLevel = "quantization_level"
    }
}

public struct OllamaModel: Decodable, Sendable, Hashable, Identifiable {
    public var name: String
    public var size: Int64
    public var digest: String?
    public var modifiedAt: String?
    public var details: OllamaModelDetails?
    public var id: String { name }

    enum CodingKeys: String, CodingKey {
        case name, size, digest, details
        case modifiedAt = "modified_at"
    }
}

struct OllamaTagsResponse: Decodable { var models: [OllamaModel] }

public struct OllamaShowResponse: Decodable, Sendable {
    public var capabilities: [String]?
    public var details: OllamaModelDetails?
    public var modelInfo: [String: JSONValue]?
    public var license: String?

    enum CodingKeys: String, CodingKey {
        case capabilities, details, license
        case modelInfo = "model_info"
    }

    /// Maximum context the architecture supports (`<arch>.context_length`).
    public var contextLength: Int? {
        modelInfo?.first(where: { $0.key.hasSuffix(".context_length") })?.value.intValue
    }
}

public struct RunningModel: Decodable, Sendable, Hashable, Identifiable {
    public var name: String
    public var size: Int64
    public var sizeVRAM: Int64?
    public var expiresAt: String?
    public var contextLength: Int?
    public var id: String { name }

    enum CodingKeys: String, CodingKey {
        case name, size
        case sizeVRAM = "size_vram"
        case expiresAt = "expires_at"
        case contextLength = "context_length"
    }
}

struct OllamaPSResponse: Decodable { var models: [RunningModel] }

public struct PullProgress: Decodable, Sendable, Equatable {
    public var status: String
    public var digest: String?
    public var total: Int64?
    public var completed: Int64?

    public var fraction: Double? {
        guard let total, total > 0, let completed else { return nil }
        return min(1, Double(completed) / Double(total))
    }
}

public struct ChatMessage: Codable, Sendable, Hashable {
    public enum Role: String, Codable, Sendable { case system, user, assistant, tool }

    public var role: Role
    public var content: String
    /// Base64-encoded images (vision models only).
    public var images: [String]?
    public var thinking: String?

    public init(role: Role, content: String, images: [String]? = nil, thinking: String? = nil) {
        self.role = role
        self.content = content
        self.images = images
        self.thinking = thinking
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        role = try c.decodeIfPresent(Role.self, forKey: .role) ?? .assistant
        content = try c.decodeIfPresent(String.self, forKey: .content) ?? ""
        images = try c.decodeIfPresent([String].self, forKey: .images)
        thinking = try c.decodeIfPresent(String.self, forKey: .thinking)
    }
}

public struct GenerationOptions: Codable, Sendable, Equatable {
    /// One context size for every call made with the shared local model. Ollama reloads the model
    /// whenever `num_ctx` changes, which costs seconds — so all meeting, screen, chat-in-meeting
    /// and summary calls use this value.
    public static let sharedContext = 16_384

    public var temperature: Double?
    public var numCtx: Int?
    public var topP: Double?
    public var seed: Int?
    public var numPredict: Int?

    public init(temperature: Double? = nil, numCtx: Int? = nil, topP: Double? = nil, seed: Int? = nil, numPredict: Int? = nil) {
        self.temperature = temperature
        self.numCtx = numCtx
        self.topP = topP
        self.seed = seed
        self.numPredict = numPredict
    }

    enum CodingKeys: String, CodingKey {
        case temperature, seed
        case numCtx = "num_ctx"
        case topP = "top_p"
        case numPredict = "num_predict"
    }
}

public struct ChatRequest: Encodable, Sendable {
    public var model: String
    public var messages: [ChatMessage]
    public var stream: Bool
    public var think: Bool?
    public var options: GenerationOptions?
    public var keepAlive: String?
    /// Structured output: a JSON schema the reply must follow.
    public var format: JSONValue?

    public init(model: String, messages: [ChatMessage], stream: Bool = true, think: Bool? = nil,
                options: GenerationOptions? = nil, keepAlive: String? = nil, format: JSONValue? = nil) {
        self.format = format
        self.model = model
        self.messages = messages
        self.stream = stream
        self.think = think
        self.options = options
        self.keepAlive = keepAlive
    }

    enum CodingKeys: String, CodingKey {
        case model, messages, stream, think, options, format
        case keepAlive = "keep_alive"
    }
}

public struct ChatResponseChunk: Decodable, Sendable {
    public var model: String?
    public var message: ChatMessage?
    public var done: Bool
    public var doneReason: String?
    public var totalDuration: Int64?
    public var loadDuration: Int64?
    public var promptEvalCount: Int?
    public var evalCount: Int?
    public var evalDuration: Int64?

    enum CodingKeys: String, CodingKey {
        case model, message, done
        case doneReason = "done_reason"
        case totalDuration = "total_duration"
        case loadDuration = "load_duration"
        case promptEvalCount = "prompt_eval_count"
        case evalCount = "eval_count"
        case evalDuration = "eval_duration"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        message = try c.decodeIfPresent(ChatMessage.self, forKey: .message)
        done = try c.decodeIfPresent(Bool.self, forKey: .done) ?? false
        doneReason = try c.decodeIfPresent(String.self, forKey: .doneReason)
        totalDuration = try c.decodeIfPresent(Int64.self, forKey: .totalDuration)
        loadDuration = try c.decodeIfPresent(Int64.self, forKey: .loadDuration)
        promptEvalCount = try c.decodeIfPresent(Int.self, forKey: .promptEvalCount)
        evalCount = try c.decodeIfPresent(Int.self, forKey: .evalCount)
        evalDuration = try c.decodeIfPresent(Int64.self, forKey: .evalDuration)
    }

    /// Metrics are only present on the final (`done`) chunk.
    public var metrics: GenerationMetrics? {
        guard done else { return nil }
        let tps: Double? = {
            guard let evalCount, let evalDuration, evalDuration > 0 else { return nil }
            return Double(evalCount) / (Double(evalDuration) / 1e9)
        }()
        return GenerationMetrics(promptTokens: promptEvalCount, outputTokens: evalCount,
                                 totalMs: totalDuration.map { Double($0) / 1e6 },
                                 loadMs: loadDuration.map { Double($0) / 1e6 }, tokensPerSecond: tps)
    }
}

public struct GenerationMetrics: Sendable, Hashable, Codable {
    public var promptTokens: Int?
    public var outputTokens: Int?
    public var totalMs: Double?
    public var loadMs: Double?
    public var tokensPerSecond: Double?

    public init(promptTokens: Int? = nil, outputTokens: Int? = nil, totalMs: Double? = nil,
                loadMs: Double? = nil, tokensPerSecond: Double? = nil) {
        self.promptTokens = promptTokens
        self.outputTokens = outputTokens
        self.totalMs = totalMs
        self.loadMs = loadMs
        self.tokensPerSecond = tokensPerSecond
    }
}

public enum OllamaError: Error, LocalizedError, Sendable, Equatable {
    case unreachable(String)
    case http(status: Int, message: String)
    case modelNotFound(String)
    case server(String)
    case decoding(String)
    case timeout
    case cancelled
    case invalidEndpoint(String)

    public var errorDescription: String? {
        switch self {
        case .unreachable(let url): "Ollama is not reachable at \(url). Make sure Ollama.app is running."
        case .http(let status, let message): "Ollama returned HTTP \(status): \(message)"
        case .modelNotFound(let model): "Model “\(model)” is not installed. Pull it from the AI Models screen."
        case .server(let message): "Ollama error: \(message)"
        case .decoding(let message): "Unexpected response from Ollama: \(message)"
        case .timeout: "The request to Ollama timed out."
        case .cancelled: "The request was cancelled."
        case .invalidEndpoint(let value): "Invalid Ollama endpoint: \(value)"
        }
    }
}
