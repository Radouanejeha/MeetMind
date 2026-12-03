import Foundation

public struct SavedAnalysis: Sendable, Identifiable, Hashable {
    public let id: UUID
    public let title: String
    public let createdAt: Date
    public let meetingID: UUID?

    public static func == (a: SavedAnalysis, b: SavedAnalysis) -> Bool { a.id == b.id }
    public func hash(into h: inout Hasher) { h.combine(id) }
}

public struct AnalysisRepository: Sendable {
    let database: Database
    public init(database: Database) { self.database = database }

    @discardableResult
    public func save(_ result: InvestigationResult, narrative: AnalysisNarrative?, meetingID: UUID? = nil) async throws -> UUID {
        let id = UUID()
        let encoder = JSONEncoder()
        try await database.execute(
            "INSERT INTO analyses (id, title, created_at, meeting_id, result_json, narrative_json) VALUES (?, ?, ?, ?, ?, ?)",
            [.text(id.uuidString), .text(result.request.title), SQLiteValue(Date()), SQLiteValue(meetingID?.uuidString),
             .text(String(decoding: try encoder.encode(result), as: UTF8.self)),
             SQLiteValue(try narrative.map { String(decoding: try encoder.encode($0), as: UTF8.self) })])
        return id
    }

    public func list() async throws -> [SavedAnalysis] {
        try await database.query("SELECT id, title, created_at, meeting_id FROM analyses ORDER BY created_at DESC").compactMap { r in
            guard let id = r.string("id").flatMap(UUID.init(uuidString:)) else { return nil }
            return SavedAnalysis(id: id, title: r.string("title") ?? "", createdAt: r.date("created_at") ?? .distantPast,
                                 meetingID: r.string("meeting_id").flatMap(UUID.init(uuidString:)))
        }
    }

    public func load(_ id: UUID) async throws -> (InvestigationResult, AnalysisNarrative?)? {
        guard let row = try await database.query("SELECT * FROM analyses WHERE id = ?", [.text(id.uuidString)]).first,
              let json = row.string("result_json") else { return nil }
        let decoder = JSONDecoder()
        let result = try decoder.decode(InvestigationResult.self, from: Data(json.utf8))
        let narrative = try row.string("narrative_json").map { try decoder.decode(AnalysisNarrative.self, from: Data($0.utf8)) }
        return (result, narrative)
    }

    public func delete(_ id: UUID) async throws {
        try await database.execute("DELETE FROM analyses WHERE id = ?", [.text(id.uuidString)])
    }

    /// Most recent analysis findings, used as context for meeting follow-up questions.
    public func latestEvidence() async throws -> String? {
        guard let first = try await list().first, let (result, narrative) = try await load(first.id) else { return nil }
        var text = "Latest analysis “\(result.request.title)” (\(result.request.dataset.sourceName)):\n\(result.evidenceText)"
        if let n = narrative, !n.rankedRecommendations.isEmpty {
            text += "\nRecommendations: " + n.rankedRecommendations.prefix(3).map(\.title).joined(separator: "; ")
        }
        return text
    }
}

// MARK: - Meeting summaries (decisions, actions)

public struct ActionItem: Sendable, Codable, Hashable {
    public let task: String
    public let owner: String
    public let deadline: String
}

public struct MeetingSummary: Sendable, Codable, Hashable {
    public let summary: String
    public let topics: [String]
    public let decisions: [String]
    public let actionItems: [ActionItem]
    public let risks: [String]
    public let problems: [String]
    public let openQuestions: [String]
}

public struct MeetingSummarizer: Sendable {
    let client: OllamaClient
    let model: String
    let thinking: Bool?

    public init(client: OllamaClient, model: String, thinking: Bool?) {
        self.client = client
        self.model = model
        self.thinking = thinking
    }

    static let schema: JSONValue = {
        let strs: JSONValue = ["type": "array", "items": ["type": "string"]]
        return ["type": "object", "properties": [
            "summary": ["type": "string"], "topics": strs, "decisions": strs, "risks": strs, "problems": strs, "open_questions": strs,
            "action_items": ["type": "array", "items": ["type": "object", "properties": [
                "task": ["type": "string"], "owner": ["type": "string"], "deadline": ["type": "string"]],
                "required": ["task", "owner", "deadline"]]],
        ], "required": ["summary", "topics", "decisions", "action_items", "risks", "problems", "open_questions"]]
    }()

    public func summarize(_ entries: [TranscriptEntry], title: String) async throws -> MeetingSummary {
        let system = ChatService.systemPrompt + """

        Summarise the meeting transcript for the meeting minutes.
        - "summary": a concise narrative of the whole discussion in 1-2 short paragraphs (what was discussed, main points and
          conclusions). No timestamps, no line-by-line details, no speaker labels like "You:" or "Meeting:".
        - "topics": the main subjects of the meeting as short phrases (2-6 items).
        - "decisions": only decisions that were explicitly agreed. Do not repeat action items here.
        - "action_items": tasks that need to be done, explicitly assigned or volunteered. Use "Unassigned" / "Not set" when an
          owner or deadline was not stated. Never invent names or dates.
        - "risks": risks or concerns raised in the discussion (one sentence each).
        Ignore small talk and the AI assistant's own answers unless they were agreed by the participants.
        """
        let transcript = MeetingAssistant.transcriptContext(entries, budgetCharacters: 40_000)
        let request = ChatRequest(model: model, messages: [ChatMessage(role: .system, content: system),
                                                           ChatMessage(role: .user, content: "Meeting: \(title)\n\n\(transcript)")],
                                  think: thinking, options: GenerationOptions(temperature: 0.1, numCtx: GenerationOptions.sharedContext, numPredict: 2_000),
                                  keepAlive: "30m", format: Self.schema)
        let j = try JSONValue.decode(Data((try await client.chat(request).message?.content ?? "{}").utf8))
        let strs: (JSONValue) -> [String] = { $0.arrayValue.compactMap(\.stringValue) }
        return MeetingSummary(summary: j["summary"].stringValue ?? "", topics: strs(j["topics"]), decisions: strs(j["decisions"]),
                              actionItems: j["action_items"].arrayValue.map {
                                  ActionItem(task: $0["task"].stringValue ?? "", owner: $0["owner"].stringValue ?? "Unassigned",
                                             deadline: $0["deadline"].stringValue ?? "Not set")
                              },
                              risks: strs(j["risks"]), problems: strs(j["problems"]), openQuestions: strs(j["open_questions"]))
    }
}

public extension MeetingRepository {
    func saveSummary(_ summary: MeetingSummary, for id: UUID) async throws {
        try await database.execute("UPDATE meetings SET summary_json = ? WHERE id = ?",
                                   [.text(String(decoding: try JSONEncoder().encode(summary), as: UTF8.self)), .text(id.uuidString)])
    }

    func summary(for id: UUID) async throws -> MeetingSummary? {
        guard let json = try await database.query("SELECT summary_json FROM meetings WHERE id = ?", [.text(id.uuidString)])
            .first?.string("summary_json") else { return nil }
        return try JSONDecoder().decode(MeetingSummary.self, from: Data(json.utf8))
    }

    /// All open action items across meetings, newest first.
    func outstandingActions() async throws -> [(MeetingRecord, ActionItem)] {
        var out: [(MeetingRecord, ActionItem)] = []
        for m in try await list() {
            if let s = try await summary(for: m.id) { out += s.actionItems.map { (m, $0) } }
        }
        return out
    }
}

// MARK: - Live problem detection (Business Analyst mode)

public struct DetectedProblem: Sendable, Hashable, Identifiable, Codable {
    public var id: String { description }
    public let description: String
    public let domain: String
    public let kpis: [String]
    public let timePeriod: String
    public let missingInformation: [String]
    public let detectedAt: Date
}

/// Detects business problems in the rolling transcript. A cheap keyword pre-filter decides when
/// to ask the LLM, so the model is not called for every sentence.
public struct ProblemDetector: Sendable {
    static let signals = ["increase", "increased", "rose", "spike", "drop", "dropped", "decrease", "declin", "deteriorat", "delay",
                          "late", "behind", "complain", "fail", "failure", "outage", "down", "slow", "cost", "below target",
                          "missed", "churn", "error", "incident", "risk", "problem", "issue", "worse"]

    public static func mightContainProblem(_ text: String) -> Bool {
        let lower = text.lowercased()
        return signals.contains { lower.contains($0) }
    }

    let client: OllamaClient
    let model: String

    public init(client: OllamaClient, model: String) {
        self.client = client
        self.model = model
    }

    public func detect(in entries: [TranscriptEntry], known: [DetectedProblem]) async throws -> DetectedProblem? {
        let schema: JSONValue = ["type": "object", "properties": [
            "is_new_business_problem": ["type": "boolean"], "description": ["type": "string"], "domain": ["type": "string"],
            "kpis": ["type": "array", "items": ["type": "string"]], "time_period": ["type": "string"],
            "missing_information": ["type": "array", "items": ["type": "string"]]],
            "required": ["is_new_business_problem", "description", "domain", "kpis", "time_period", "missing_information"]]
        let knownList = known.map { "- \($0.description)" }.joined(separator: "\n")
        let prompt = """
        Recent meeting transcript:
        \(MeetingAssistant.transcriptContext(Array(entries.suffix(12)), budgetCharacters: 4_000))

        Already identified problems:
        \(knownList.isEmpty ? "(none)" : knownList)

        Does the most recent discussion describe a NEW, concrete business problem (e.g. a KPI deteriorating, delays, rising costs,
        complaints, failures)? Only use what was said. If yes, describe it in one sentence.
        """
        let request = ChatRequest(model: model, messages: [ChatMessage(role: .user, content: prompt)], think: false,
                                  options: GenerationOptions(temperature: 0, numCtx: GenerationOptions.sharedContext, numPredict: 400), keepAlive: "30m", format: schema)
        let j = try JSONValue.decode(Data((try await client.chat(request).message?.content ?? "{}").utf8))
        guard j["is_new_business_problem"].boolValue == true, let d = j["description"].stringValue, !d.isEmpty else { return nil }
        return DetectedProblem(description: d, domain: j["domain"].stringValue ?? "", kpis: j["kpis"].arrayValue.compactMap(\.stringValue),
                               timePeriod: j["time_period"].stringValue ?? "", missingInformation: j["missing_information"].arrayValue.compactMap(\.stringValue),
                               detectedAt: Date())
    }
}
