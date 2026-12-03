import Foundation
import Testing
@testable import MeetMindCore

/// Diagnostic: runs real questions against a copy of the user's database (MEETMIND_LIVE_DB=path).
@Suite("Live knowledge probe", .enabled(if: ProcessInfo.processInfo.environment["MEETMIND_LIVE_DB"] != nil))
struct LiveKnowledgeProbe {
    @Test func probe() async throws {
        let db = try Database(url: URL(fileURLWithPath: ProcessInfo.processInfo.environment["MEETMIND_LIVE_DB"]!))
        let service = KnowledgeService(database: db, vectors: VectorStore(database: db), ollama: OllamaClient())
        let kbs = try await service.knowledgeBases().filter { $0.chunkCount > 0 }
        for q in ["What services does Dukhan Bank offer?", "Tell me about Dukhan Bank", "What are the home finance options at Dukhan Bank?",
                  "Who is on the Shariah advisory board?", "What credit cards does Dukhan Bank have?", "What is the Dukhan Bank sukuk program?"] {
            let start = ContinuousClock.now
            let hits = try await service.search(q, in: kbs, limit: 6)
            print("Q: \(q) (\(start.duration(to: .now)))")
            for h in hits { print("   \(String(format: "%.4f", h.score)) \(h.citation.prefix(110)) | \(h.text.prefix(80).replacingOccurrences(of: "\n", with: " "))") }
        }
    }
}

@Suite("Live knowledge answers", .enabled(if: ProcessInfo.processInfo.environment["MEETMIND_LIVE_DB"] != nil))
@MainActor
struct LiveKnowledgeAnswers {
    @Test func answersFromTheWebsite() async throws {
        let db = try Database(url: URL(fileURLWithPath: ProcessInfo.processInfo.environment["MEETMIND_LIVE_DB"]!))
        let vectors = VectorStore(database: db)
        let service = KnowledgeService(database: db, vectors: vectors, ollama: OllamaClient())
        let kbs = try await service.knowledgeBases().filter { $0.chunkCount > 0 }
        let services = IntelligenceServices(ollama: OllamaClient(), reasoningModel: "qwen3.5:9b", visionModel: nil,
                                            knowledge: MeetingKnowledgeStore(database: db, vectors: vectors, ollama: OllamaClient(), embeddingModel: "qwen3-embedding:0.6b"),
                                            meetings: MeetingRepository(database: db),
                                            documents: { q in (try? await service.search(q, in: kbs, limit: 6)) ?? [] },
                                            latestAnalysis: { nil }, rerunAnalysis: nil, screenshotsDirectory: nil, screenshotRetentionDays: 0)
        let intel = MeetingIntelligence(servicesProvider: { services })
        intel.agentName = "Norah"
        for q in ["Can you tell me about Dukhan Bank?", "What home finance options does Dukhan Bank have?", "What services does Dukhan Bank offer to companies?"] {
            let a = try await intel.ask(q, transcript: [], spoken: true, askedBy: .meeting) { _ in }
            print("Q: \(q)\nA: \(a.text)\nSOURCES: \(a.sources.prefix(3))\n")
        }
    }
}

@Suite("Live operator prompt", .enabled(if: ProcessInfo.processInfo.environment["MEETMIND_LIVE_DB"] != nil))
@MainActor
struct LiveOperatorPrompt {
    @Test func followsOperatorInstructions() async throws {
        let db = try Database(url: URL(fileURLWithPath: ProcessInfo.processInfo.environment["MEETMIND_LIVE_DB"]!))
        let raw = try await db.query("SELECT value FROM settings WHERE key = 'app_settings'").first?.string("value") ?? "{}"
        let settings = try SettingsCoding.decode(Data(raw.utf8), defaults: AppSettings())
        AgentPrompt.setInstructions(settings.agentInstructions)
        let vectors = VectorStore(database: db)
        let service = KnowledgeService(database: db, vectors: vectors, ollama: OllamaClient())
        let kbs = try await service.knowledgeBases().filter { $0.chunkCount > 0 }
        let services = IntelligenceServices(ollama: OllamaClient(), reasoningModel: "qwen3.5:9b", visionModel: nil,
                                            knowledge: MeetingKnowledgeStore(database: db, vectors: vectors, ollama: OllamaClient(), embeddingModel: "qwen3-embedding:0.6b"),
                                            meetings: MeetingRepository(database: db),
                                            documents: { q in (try? await service.search(q, in: kbs, limit: 6)) ?? [] },
                                            latestAnalysis: { nil }, rerunAnalysis: nil, screenshotsDirectory: nil, screenshotRetentionDays: 0)
        let intel = MeetingIntelligence(servicesProvider: { services })
        intel.agentName = settings.listening.agentName
        for q in ["Who are you?", "What credit cards does Dukhan Bank have?"] {
            let a = try await intel.ask(q, transcript: [], spoken: false, askedBy: .you)
            print("Q: \(q)\nA: \(a.text)\nSOURCES: \(a.sources.prefix(3))\n")
            #expect(a.text.range(of: #"\[[A-Z]\d+\]"#, options: .regularExpression) == nil)
        }
    }
}
