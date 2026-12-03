import Foundation
import Testing
@testable import MeetMindCore

@Suite("OllamaClient (wire format)")
struct OllamaClientTests {
    @Test func listsModels() async throws {
        let (client, _) = StubURLProtocol.client { req in
            #expect(req.url?.path == "/api/tags")
            return (200, Data(#"{"models":[{"name":"qwen3.5:9b","size":7600000000,"details":{"family":"qwen3_5","parameter_size":"9.7B","quantization_level":"nvfp4"}}]}"#.utf8))
        }
        let models = try await client.listModels()
        #expect(models.map(\.name) == ["qwen3.5:9b"])
        #expect(models[0].details?.parameterSize == "9.7B")
    }

    @Test func showParsesCapabilitiesAndContext() async throws {
        let (client, _) = StubURLProtocol.client { _ in
            (200, Data(#"{"capabilities":["completion","vision","thinking"],"model_info":{"qwen3_5.context_length":262144,"general.architecture":"qwen3_5"}}"#.utf8))
        }
        let show = try await client.show("qwen3.5:9b")
        #expect(show.capabilities == ["completion", "vision", "thinking"])
        #expect(show.contextLength == 262_144)
    }

    @Test func streamsChatChunksAndMetrics() async throws {
        let (client, host) = StubURLProtocol.client { _ in
            (200, ndjson([
                #"{"model":"m","message":{"role":"assistant","content":"","thinking":"hmm"},"done":false}"#,
                #"{"model":"m","message":{"role":"assistant","content":"Hello"},"done":false}"#,
                #"{"model":"m","message":{"role":"assistant","content":" world"},"done":false}"#,
                #"{"model":"m","message":{"role":"assistant","content":""},"done":true,"done_reason":"stop","total_duration":2000000000,"load_duration":500000000,"prompt_eval_count":12,"eval_count":40,"eval_duration":1000000000}"#,
            ]))
        }
        var text = "", thinking = ""
        var metrics: GenerationMetrics?
        for try await chunk in client.chatStream(ChatRequest(model: "m", messages: [ChatMessage(role: .user, content: "hi")],
                                                             think: true, options: GenerationOptions(numCtx: 4096))) {
            text += chunk.message?.content ?? ""
            thinking += chunk.message?.thinking ?? ""
            if chunk.done { metrics = chunk.metrics }
        }
        #expect(text == "Hello world")
        #expect(thinking == "hmm")
        #expect(metrics?.outputTokens == 40)
        #expect(metrics?.tokensPerSecond == 40)
        #expect(metrics?.loadMs == 500)

        let body = try #require(StubURLProtocol.recorded(host).first?.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["stream"] as? Bool == true)
        #expect(json["think"] as? Bool == true)
        #expect((json["options"] as? [String: Any])?["num_ctx"] as? Int == 4096)
    }

    @Test func surfacesErrorLinesInsideStream() async throws {
        let (client, _) = StubURLProtocol.client { _ in
            (200, ndjson([#"{"message":{"role":"assistant","content":"a"},"done":false}"#, #"{"error":"model runner crashed"}"#]))
        }
        await #expect(throws: OllamaError.server("model runner crashed")) {
            for try await _ in client.chatStream(ChatRequest(model: "m", messages: [])) {}
        }
    }

    @Test func mapsMissingModel() async throws {
        let (client, _) = StubURLProtocol.client { _ in (404, Data(#"{"error":"model 'nope' not found"}"#.utf8)) }
        await #expect(throws: OllamaError.modelNotFound("nope")) {
            for try await _ in client.chatStream(ChatRequest(model: "nope", messages: [])) {}
        }
    }

    @Test func mapsUnreachableHost() async throws {
        let client = OllamaClient(baseURL: URL(string: "http://127.0.0.1:9")!, requestTimeout: 3)
        await #expect(throws: OllamaError.unreachable("http://127.0.0.1:9")) { try await client.version() }
    }

    @Test func pullReportsProgress() async throws {
        let (client, _) = StubURLProtocol.client { _ in
            (200, ndjson([#"{"status":"pulling manifest"}"#,
                          #"{"status":"pulling abc","digest":"abc","total":100,"completed":50}"#,
                          #"{"status":"success"}"#]))
        }
        var fractions: [Double?] = []
        for try await p in client.pull("x") { fractions.append(p.fraction) }
        #expect(fractions == [nil, 0.5, nil])
    }
}

@Suite("ModelCatalog")
struct ModelCatalogTests {
    let models = [
        ModelDescriptor(name: "qwen3.5:9b", sizeBytes: 7_600_000_000, capabilities: [.completion, .vision, .thinking]),
        ModelDescriptor(name: "qwen3:14b", sizeBytes: 9_300_000_000, capabilities: [.completion, .thinking]),
        ModelDescriptor(name: "qwen3-embedding:0.6b", sizeBytes: 640_000_000, capabilities: [.embedding]),
    ]

    @Test func neverOffersTextOnlyModelForVision() throws {
        #expect(ModelCatalog.candidates(for: .vision, in: models).map(\.name) == ["qwen3.5:9b"])
        #expect(throws: ModelValidationError.missingCapability(model: "qwen3:14b", role: .vision)) {
            try ModelCatalog.validate("qwen3:14b", for: .vision, in: models)
        }
        #expect(throws: ModelValidationError.notInstalled("ghost")) {
            try ModelCatalog.validate("ghost", for: .reasoning, in: models)
        }
    }

    @Test func resolvesPreferredOrFallsBack() {
        #expect(ModelCatalog.resolve(preferred: "qwen3.5:9b", for: .reasoning, in: models)?.name == "qwen3.5:9b")
        #expect(ModelCatalog.resolve(preferred: "missing", for: .reasoning, in: models)?.name == "qwen3:14b")
        #expect(ModelCatalog.resolve(preferred: nil, for: .embedding, in: models)?.name == "qwen3-embedding:0.6b")
    }

    @Test func memoryFitOn24GB() {
        let ram: UInt64 = 24 * 1_073_741_824
        #expect(ModelCatalog.memoryFit(models[0], contextTokens: 16_384, physicalMemory: ram) == .comfortable)
        let huge = ModelDescriptor(name: "70b", sizeBytes: 40_000_000_000, capabilities: [.completion])
        #expect(ModelCatalog.memoryFit(huge, contextTokens: 8_192, physicalMemory: ram) == .tooLarge)
    }

    @Test func descriptorUsesReportedCapabilities() throws {
        let model = OllamaModel(name: "e", size: 1, digest: nil, modifiedAt: nil, details: nil)
        let show = try JSONDecoder().decode(OllamaShowResponse.self, from: Data(#"{"capabilities":["embedding","futurecap"]}"#.utf8))
        #expect(ModelCatalog.descriptor(model: model, show: show).capabilities == [.embedding])
    }
}

@Suite("Context window")
struct ContextWindowTests {
    @Test func keepsNewestMessagesWithinBudget() {
        let cid = UUID()
        let history = (0..<20).map { i in
            StoredMessage(conversationID: cid, role: i.isMultiple(of: 2) ? .user : .assistant,
                          content: "message \(i) " + String(repeating: "x", count: 350), thinking: "secret reasoning")
        }
        let built = ContextWindow.build(system: "sys", history: history, budget: 600)
        #expect(built.first?.role == .system)
        #expect(built.last?.content.hasPrefix("message 19") == true)
        #expect(built.count < 21)
        #expect(built.allSatisfy { $0.thinking == nil })
    }

    @Test func alwaysKeepsLatestMessageEvenIfLarge() {
        let m = StoredMessage(conversationID: UUID(), role: .user, content: String(repeating: "y", count: 10_000))
        #expect(ContextWindow.build(system: "s", history: [m], budget: 100).count == 2)
    }
}

@Suite("ChatService")
struct ChatServiceTests {
    @Test func persistsUserAndAssistantMessages() async throws {
        let db = try await makeMigratedDatabase()
        let repo = ConversationRepository(database: db)
        let (client, _) = StubURLProtocol.client { _ in
            (200, ndjson([#"{"message":{"role":"assistant","content":"Answer"},"done":false}"#,
                          #"{"message":{"role":"assistant","content":""},"done":true,"eval_count":3,"eval_duration":100000000}"#]))
        }
        let service = ChatService(client: client, repository: repo)
        let conversation = try await repo.create(title: "Test", model: "m")
        var streamed = ""
        var completed: StoredMessage?
        for try await event in service.send("Question?", conversation: conversation, history: [],
                                            configuration: ChatConfiguration(model: "m")) {
            switch event {
            case .content(let c): streamed += c
            case .completed(let m): completed = m
            case .thinking: break
            }
        }
        #expect(streamed == "Answer")
        #expect(completed?.metrics?.outputTokens == 3)
        let stored = try await repo.messages(in: conversation.id)
        #expect(stored.map(\.role) == [.user, .assistant])
        #expect(stored.map(\.content) == ["Question?", "Answer"])
        #expect(stored[1].metrics?.tokensPerSecond == 30)

        try await repo.delete(conversation.id)
        #expect(try await repo.messages(in: conversation.id).isEmpty) // cascade
    }
}

// MARK: - Integration (real Ollama). Run with MEETMIND_INTEGRATION=1.

@Suite("Ollama integration", .enabled(if: integrationEnabled), .serialized)
struct OllamaIntegrationTests {
    let client = OllamaClient(requestTimeout: 300)

    @Test func discoversInstalledModelsWithCapabilities() async throws {
        let version = try await client.version()
        #expect(!version.isEmpty)
        let catalog = try await ModelCatalog.load(using: client)
        #expect(!catalog.isEmpty)
        for m in catalog {
            print("MODEL \(m.name) caps=\(m.capabilities.map(\.rawValue).sorted()) ctx=\(m.contextLength ?? 0) size=\(m.sizeBytes)")
        }
    }

    @Test func streamsARealAnswerAndBenchmarks() async throws {
        let catalog = try await ModelCatalog.load(using: client)
        let model = try #require(ModelCatalog.resolve(preferred: "qwen3.5:9b", for: .reasoning, in: catalog))
        let db = try await makeMigratedDatabase()
        let repo = ConversationRepository(database: db)
        let conversation = try await repo.create(title: "Integration", model: model.name)
        var text = ""
        var chunks = 0
        for try await event in ChatService(client: client, repository: repo).send(
            "Reply with exactly the word: READY", conversation: conversation, history: [],
            configuration: ChatConfiguration(model: model.name, thinking: model.capabilities.contains(.thinking) ? false : nil, options: GenerationOptions(temperature: 0, numCtx: 4096, numPredict: 400))) {
            if case .content(let c) = event { text += c; chunks += 1 }
        }
        print("ANSWER chunks=\(chunks) text=\(text)")
        #expect(text.localizedCaseInsensitiveContains("READY"))

        let result = try await ModelBenchmark(client: client, database: db).run(model: model.name, contextTokens: 16_384, supportsThinking: model.capabilities.contains(.thinking))
        print("BENCH model=\(result.model) load=\(result.loadMs ?? -1)ms tps=\(result.tokensPerSecond ?? -1) total=\(result.totalMs ?? -1)ms resident=\(result.residentBytes ?? -1) vram=\(result.vramBytes ?? -1)")
        #expect((result.tokensPerSecond ?? 0) > 0)
        // Other integration suites run in parallel and may reload the model immediately, so only the
        // unload request itself is asserted here (verified in isolation in TESTING.md).
        try await client.unload(model.name)
    }
}

@Suite("Agent instructions", .serialized)
struct AgentPromptTests {
    @Test func customInstructionsKeepSafetyRules() {
        defer { AgentPrompt.setInstructions(nil) }
        AgentPrompt.setInstructions("You are Bob, a banking operations analyst. Always answer in French.")
        #expect(ChatService.systemPrompt.hasPrefix("You are Bob"))
        #expect(ChatService.systemPrompt.contains("Never invent numbers"))
        AgentPrompt.setInstructions("   ")
        #expect(AgentPrompt.currentInstructions == AgentPrompt.defaultInstructions)
    }
}
