import Foundation

/// Answers questions asked during a meeting, grounded in the live transcript (and, when
/// available, retrieved knowledge). Replies are short and speakable.
public struct MeetingAssistant: Sendable {
    public static let meetingRules = """
    You are taking part in a live business meeting as an AI colleague. Participants know you are an AI; you do not need to say so.
    - Use the meeting conversation and any provided knowledge. If they do not contain the answer, say so briefly and what is needed.
    - Never invent figures, names, dates or sources.
    - In the conversation, "You" is the person operating MeetMind and "Meeting" is the other participants.
    """

    let client: OllamaClient
    let model: String
    let thinking: Bool?
    let options: GenerationOptions
    public var communication = CommunicationSettings()

    public init(client: OllamaClient, model: String, thinking: Bool?, options: GenerationOptions) {
        self.client = client
        self.model = model
        self.thinking = thinking
        self.options = options
    }

    public func answer(question: String, askedBy: TranscriptSource, transcript: [TranscriptEntry],
                       knowledge: String? = nil) async throws -> (text: String, metrics: GenerationMetrics?) {
        var user = "Meeting transcript so far (oldest first):\n\(Self.transcriptContext(transcript))\n\n"
        if let knowledge, !knowledge.isEmpty { user += "Relevant knowledge:\n\(knowledge)\n\n" }
        user += "Question from \(askedBy.label): \(question)"
        let request = ChatRequest(model: model,
                                  messages: [ChatMessage(role: .system, content: AgentPrompt.compose(Self.meetingRules + "\n"
                                                + NaturalResponseGenerator.communicationRules(communication, spoken: true))),
                                             ChatMessage(role: .user, content: user)],
                                  think: thinking, options: options, keepAlive: "30m")
        let response = try await client.chat(request)
        let text = NaturalResponseGenerator.polish(response.message?.content ?? "")
        return (text, response.metrics)
    }

    /// Formats the newest transcript lines that fit into `budgetCharacters`.
    public static func transcriptContext(_ entries: [TranscriptEntry], budgetCharacters: Int = 12_000) -> String {
        var lines: [String] = []
        var used = 0
        for e in entries.reversed() {
            let minutes = Int(e.offset) / 60, seconds = Int(e.offset) % 60
            let line = String(format: "[%02d:%02d] %@: %@", minutes, seconds, e.source.label, e.text)
            if used + line.count > budgetCharacters, !lines.isEmpty { break }
            used += line.count
            lines.append(line)
        }
        return lines.isEmpty ? "(nothing has been said yet)" : lines.reversed().joined(separator: "\n")
    }
}
