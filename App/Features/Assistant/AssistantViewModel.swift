import Foundation
import MeetMindCore
import Observation

/// Lives for the app's lifetime (owned by AppEnvironment) so a streaming answer
/// continues while the user navigates elsewhere.
@MainActor
@Observable
final class AssistantViewModel {
    private let core: CoreContainer
    private unowned let environment: AppEnvironment

    private(set) var conversations: [Conversation] = []
    private(set) var selectedID: UUID?
    private(set) var messages: [StoredMessage] = []
    private(set) var streamingContent = ""
    private(set) var streamingThinking = ""
    private(set) var isStreaming = false
    var draft = ""
    var errorMessage: String?
    /// Explicit model override for this session; falls back to the configured reasoning model.
    var modelOverride: String?
    var thinkingEnabled: Bool
    /// Ground answers in the knowledge bases (retrieved passages are added as cited sources).
    var useKnowledge = true
    private(set) var lastSources: [RetrievedPassage] = []

    private var streamTask: Task<Void, Never>?

    init(core: CoreContainer, environment: AppEnvironment) {
        self.core = core
        self.environment = environment
        self.thinkingEnabled = environment.settings.ollama.enableThinking
    }

    var availableModels: [ModelDescriptor] { ModelCatalog.candidates(for: .reasoning, in: environment.models) }

    var activeModel: ModelDescriptor? {
        ModelCatalog.resolve(preferred: modelOverride ?? environment.settings.models.reasoningModel,
                             for: .reasoning, in: environment.models)
    }

    var selectedConversation: Conversation? { conversations.first { $0.id == selectedID } }

    func load() async {
        do {
            conversations = try await core.conversations.list()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func select(_ id: UUID?) async {
        guard !isStreaming, id != selectedID else { return }
        selectedID = id
        guard let id else { messages = []; return }
        do {
            messages = try await core.conversations.messages(in: id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func newConversation() {
        guard !isStreaming else { return }
        selectedID = nil
        messages = []
    }

    func delete(_ conversation: Conversation) async {
        do {
            try await core.conversations.delete(conversation.id)
            try? await core.audit.record(action: "conversation.deleted", detail: conversation.id.uuidString)
            if selectedID == conversation.id { newConversation() }
            await load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func rename(_ conversation: Conversation, to title: String) async {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try? await core.conversations.rename(conversation.id, to: trimmed)
        await load()
    }

    func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isStreaming else { return }
        guard let model = activeModel else {
            errorMessage = environment.modelsError ?? "No reasoning model is installed. Open AI Models to download one."
            return
        }
        environment.speech.stop() // a new question interrupts any answer being spoken
        draft = ""
        errorMessage = nil
        isStreaming = true
        streamingContent = ""
        streamingThinking = ""

        let settings = environment.settings.ollama
        let configuration = ChatConfiguration(
            model: model.name,
            thinking: model.capabilities.contains(.thinking) ? thinkingEnabled : nil,
            options: GenerationOptions(temperature: settings.temperature, numCtx: settings.contextTokens),
            keepAlive: "\(settings.keepAliveMinutes)m",
            historyBudgetTokens: Int(Double(settings.contextTokens) * 0.75))
        let service = ChatService(client: environment.ollama, repository: core.conversations)

        streamTask = Task {
            do {
                let conversation: Conversation
                if let existing = selectedConversation {
                    conversation = existing
                } else {
                    conversation = try await core.conversations.create(title: String(text.prefix(60)), model: model.name)
                    conversations.insert(conversation, at: 0)
                    selectedID = conversation.id
                }
                let history = messages
                messages.append(StoredMessage(conversationID: conversation.id, role: .user, content: text))
                let passages = useKnowledge ? await environment.retrieveKnowledge(for: text) : []
                lastSources = passages
                let context = passages.isEmpty ? nil : KnowledgeService.evidenceBlock(passages)
                for try await event in service.send(text, conversation: conversation, history: history,
                                                    configuration: configuration, context: context) {
                    switch event {
                    case .thinking(let delta): streamingThinking += delta
                    case .content(let delta): streamingContent += delta
                    case .completed(let reply):
                        if environment.settings.voice.speakAssistantReplies, !reply.stopped, !reply.content.isEmpty {
                            environment.speak(reply.content)
                        }
                    }
                }
            } catch OllamaError.cancelled {
                // Stopped by the user; the partial answer has been saved.
            } catch {
                errorMessage = error.localizedDescription
            }
            isStreaming = false
            streamingContent = ""
            streamingThinking = ""
            if let id = selectedID { messages = (try? await core.conversations.messages(in: id)) ?? messages }
            await load()
        }
    }

    func stop() {
        streamTask?.cancel()
    }

    var speakReplies: Bool { environment.settings.voice.speakAssistantReplies }

    func setSpeakReplies(_ on: Bool) async {
        var settings = environment.settings
        settings.voice.speakAssistantReplies = on
        if !on { environment.speech.stop() }
        do { try await environment.updateSettings(settings) } catch { errorMessage = error.localizedDescription }
    }

    func speak(_ message: StoredMessage) { environment.speak(message.content) }

    var isSpeaking: Bool { environment.speech.isActive }

    var voiceDescription: String { environment.activeVoiceDescription }
    var voiceWarning: String? {
        guard speakReplies else { return nil }
        return environment.speechDecision().reason ?? environment.speech.notice
    }

    func stopSpeaking() { environment.speech.stop() }
}
