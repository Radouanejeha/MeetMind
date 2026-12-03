import Foundation

public struct ChatConfiguration: Sendable, Equatable {
    public var model: String
    /// `true`/`false` is sent to thinking-capable models; `nil` for models without the capability
    /// (thinking models such as Qwen 3.5 think by default unless `false` is sent explicitly).
    public var thinking: Bool?
    public var options: GenerationOptions
    public var keepAlive: String?
    /// Token budget for the history sent to the model (≤ `options.numCtx`).
    public var historyBudgetTokens: Int

    public init(model: String, thinking: Bool? = nil, options: GenerationOptions = .init(),
                keepAlive: String? = nil, historyBudgetTokens: Int = 12_000) {
        self.model = model
        self.thinking = thinking
        self.options = options
        self.keepAlive = keepAlive
        self.historyBudgetTokens = historyBudgetTokens
    }
}

public enum ChatEvent: Sendable {
    case thinking(String)
    case content(String)
    case completed(StoredMessage)
}

/// Selects which history fits into the model's context window.
public enum ContextWindow {
    /// Conservative estimate (~3.5 characters per token for English/Arabic mixed text).
    public static func estimateTokens(_ text: String) -> Int { Int((Double(text.count) / 3.5).rounded(.up)) + 4 }

    /// Keeps the system prompt and the newest messages that fit within `budget` tokens.
    /// Previous "thinking" traces are never re-sent.
    public static func build(system: String, history: [StoredMessage], budget: Int) -> [ChatMessage] {
        var remaining = budget - estimateTokens(system)
        var selected: [ChatMessage] = []
        for message in history.reversed() where message.role != .system {
            let cost = estimateTokens(message.content)
            if cost > remaining, !selected.isEmpty { break }
            remaining -= cost
            selected.append(ChatMessage(role: message.role, content: message.content))
        }
        return [ChatMessage(role: .system, content: system)] + selected.reversed()
    }
}

/// Runs a streamed assistant turn and persists both sides of the exchange.
public struct ChatService: Sendable {
    /// Editable instructions + fixed safety rules (see `AgentPrompt`).
    public static var systemPrompt: String { AgentPrompt.systemPrompt }

    let client: OllamaClient
    let repository: ConversationRepository
    private let log = Log("chat")

    public init(client: OllamaClient, repository: ConversationRepository) {
        self.client = client
        self.repository = repository
    }

    /// Saves `userMessage`, streams the reply, then saves the assistant message (also on cancellation,
    /// marked as stopped, if any text was produced).
    /// - Parameter context: optional evidence (e.g. retrieved documents) added as a system message for this turn only.
    public func send(_ userText: String, conversation: Conversation, history: [StoredMessage],
                     configuration: ChatConfiguration, context: String? = nil) -> AsyncThrowingStream<ChatEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let user = StoredMessage(conversationID: conversation.id, role: .user, content: userText)
                var content = ""
                var thinking = ""
                var metrics: GenerationMetrics?
                do {
                    try await repository.append(user)
                    var system = Self.systemPrompt
                    if let context, !context.isEmpty {
                        system += "\n\nNumbered sources from the user's knowledge bases. Base factual claims on them and cite like [1]. If they do not answer the question, say so.\n\(context)"
                    }
                    let messages = ContextWindow.build(system: system, history: history + [user],
                                                       budget: configuration.historyBudgetTokens)
                    let request = ChatRequest(model: configuration.model, messages: messages,
                                              think: configuration.thinking,
                                              options: configuration.options, keepAlive: configuration.keepAlive)
                    log.info("chat start model=\(configuration.model) messages=\(messages.count)")
                    for try await chunk in client.chatStream(request) {
                        if let t = chunk.message?.thinking, !t.isEmpty {
                            thinking += t
                            continuation.yield(.thinking(t))
                        }
                        if let c = chunk.message?.content, !c.isEmpty {
                            content += c
                            continuation.yield(.content(c))
                        }
                        if chunk.done { metrics = chunk.metrics }
                    }
                    let reply = StoredMessage(conversationID: conversation.id, role: .assistant, content: content,
                                              thinking: thinking.isEmpty ? nil : thinking,
                                              model: configuration.model, metrics: metrics)
                    try await repository.append(reply)
                    log.info("chat done tokens=\(metrics?.outputTokens ?? 0) tps=\(metrics?.tokensPerSecond.map { String(format: "%.1f", $0) } ?? "-")")
                    continuation.yield(.completed(reply))
                    continuation.finish()
                } catch {
                    let cancelled = Task.isCancelled || (error as? OllamaError) == .cancelled
                    if cancelled, !content.isEmpty {
                        let partial = StoredMessage(conversationID: conversation.id, role: .assistant, content: content,
                                                    thinking: thinking.isEmpty ? nil : thinking,
                                                    model: configuration.model, stopped: true)
                        try? await repository.append(partial)
                        continuation.yield(.completed(partial))
                    }
                    log.warning("chat ended: \(error.localizedDescription)")
                    continuation.finish(throwing: cancelled ? OllamaError.cancelled : error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
