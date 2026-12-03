import Foundation

public enum ModelCapability: String, Sendable, Codable, CaseIterable, Hashable {
    case completion, vision, tools, thinking, embedding, insert
}

public enum ModelRole: String, Sendable, CaseIterable, Identifiable {
    case reasoning, vision, embedding

    public var id: String { rawValue }

    public var requiredCapability: ModelCapability {
        switch self {
        case .reasoning: .completion
        case .vision: .vision
        case .embedding: .embedding
        }
    }

    public var title: String {
        switch self {
        case .reasoning: "Reasoning"
        case .vision: "Vision"
        case .embedding: "Embeddings"
        }
    }
}

public struct ModelDescriptor: Sendable, Hashable, Identifiable {
    public var name: String
    public var sizeBytes: Int64
    public var parameterSize: String?
    public var quantization: String?
    public var family: String?
    public var capabilities: Set<ModelCapability>
    public var contextLength: Int?

    public var id: String { name }

    public init(name: String, sizeBytes: Int64, parameterSize: String? = nil, quantization: String? = nil,
                family: String? = nil, capabilities: Set<ModelCapability>, contextLength: Int? = nil) {
        self.name = name
        self.sizeBytes = sizeBytes
        self.parameterSize = parameterSize
        self.quantization = quantization
        self.family = family
        self.capabilities = capabilities
        self.contextLength = contextLength
    }

    public func supports(_ role: ModelRole) -> Bool { capabilities.contains(role.requiredCapability) }
}

public enum MemoryFit: Sendable, Equatable {
    case comfortable, tight, tooLarge
}

public enum ModelValidationError: Error, LocalizedError, Equatable {
    case notInstalled(String)
    case missingCapability(model: String, role: ModelRole)

    public var errorDescription: String? {
        switch self {
        case .notInstalled(let m): "“\(m)” is not installed in Ollama."
        case .missingCapability(let m, let role):
            "“\(m)” does not support \(role.title.lowercased()) (\(role.requiredCapability.rawValue) capability missing)."
        }
    }
}

/// Builds capability-aware descriptors from Ollama and enforces role compatibility
/// (for example, images are never sent to a text-only model).
public enum ModelCatalog {
    public static func load(using client: OllamaClient) async throws -> [ModelDescriptor] {
        let models = try await client.listModels()
        return try await withThrowingTaskGroup(of: ModelDescriptor.self) { group in
            for model in models {
                group.addTask {
                    let show = try? await client.show(model.name)
                    return descriptor(model: model, show: show)
                }
            }
            var result: [ModelDescriptor] = []
            for try await d in group { result.append(d) }
            return result.sorted { $0.name < $1.name }
        }
    }

    public static func descriptor(model: OllamaModel, show: OllamaShowResponse?) -> ModelDescriptor {
        let details = show?.details ?? model.details
        var caps = Set((show?.capabilities ?? []).compactMap(ModelCapability.init(rawValue:)))
        if caps.isEmpty, show == nil, !(model.details?.family ?? "").contains("bert") {
            caps.insert(.completion) // Older Ollama versions do not report capabilities.
        }
        return ModelDescriptor(name: model.name, sizeBytes: model.size, parameterSize: details?.parameterSize,
                               quantization: details?.quantizationLevel, family: details?.family,
                               capabilities: caps, contextLength: show?.contextLength)
    }

    public static func candidates(for role: ModelRole, in models: [ModelDescriptor]) -> [ModelDescriptor] {
        models.filter { $0.supports(role) }
    }

    @discardableResult
    public static func validate(_ name: String, for role: ModelRole, in models: [ModelDescriptor]) throws -> ModelDescriptor {
        guard let model = models.first(where: { $0.name == name }) else { throw ModelValidationError.notInstalled(name) }
        guard model.supports(role) else { throw ModelValidationError.missingCapability(model: name, role: role) }
        return model
    }

    /// Picks the configured model if valid, otherwise the best installed candidate.
    public static func resolve(preferred: String?, for role: ModelRole, in models: [ModelDescriptor]) -> ModelDescriptor? {
        if let preferred, let m = try? validate(preferred, for: role, in: models) { return m }
        return candidates(for: role, in: models).max { $0.sizeBytes < $1.sizeBytes }
    }

    /// Rough resident-size estimate: weights + runtime overhead + KV cache. A heuristic only;
    /// measured values come from `/api/ps` after loading (see `ModelBenchmark`).
    public static func estimatedResidentBytes(_ model: ModelDescriptor, contextTokens: Int) -> Int64 {
        let weights = Double(model.sizeBytes) * 1.1
        let kvCache = Double(contextTokens) * 64 * 1_024
        return Int64(weights + kvCache)
    }

    /// Budget: 60% of physical memory, leaving room for macOS, ASR, embeddings and the app.
    public static func memoryFit(_ model: ModelDescriptor, contextTokens: Int, physicalMemory: UInt64) -> MemoryFit {
        let needed = Double(estimatedResidentBytes(model, contextTokens: contextTokens))
        let budget = Double(physicalMemory) * 0.6
        if needed <= budget * 0.75 { return .comfortable }
        if needed <= budget { return .tight }
        return .tooLarge
    }
}
