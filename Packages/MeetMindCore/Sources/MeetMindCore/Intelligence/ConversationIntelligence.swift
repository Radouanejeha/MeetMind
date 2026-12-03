import Foundation

/// Groups transcript lines into meaningful segments (not every fragment is indexed).
public struct ConversationSegmenter: Sendable {
    public var minimumEntries = 6
    public var minimumSpan: TimeInterval = 90
    public var maximumSpan: TimeInterval = 300
    private var buffer: [TranscriptEntry] = []

    public init() {}

    public var pendingCount: Int { buffer.count }

    /// Returns a completed segment when the buffer is long enough.
    public mutating func add(_ entry: TranscriptEntry) -> [TranscriptEntry]? {
        guard entry.source == .you || entry.source == .meeting || entry.source == .file else { return nil }
        buffer.append(entry)
        guard let first = buffer.first else { return nil }
        let span = entry.offset - first.offset
        if (buffer.count >= minimumEntries && span >= minimumSpan) || span >= maximumSpan || buffer.count >= 40 {
            defer { buffer = [] }
            return buffer
        }
        return nil
    }

    /// Remaining lines (meeting end).
    public mutating func flush() -> [TranscriptEntry]? {
        defer { buffer = [] }
        return buffer.count >= 2 ? buffer : nil
    }
}

/// Structured extraction from one conversation segment.
public struct SegmentAnalysis: Codable, Sendable, Hashable {
    public struct Action: Codable, Sendable, Hashable { public var task: String; public var owner: String; public var deadline: String }

    public var topic: String
    public var summary: String
    public var businessProblems: [String]
    public var technicalIssues: [String]
    public var projectUpdates: [String]
    public var decisions: [String]
    public var actionItems: [Action]
    public var risks: [String]
    public var openQuestions: [String]
    public var kpisAndNumbers: [String]
    public var systemsAndErrorCodes: [String]
    public var disagreements: [String]

    static let schema: JSONValue = {
        let str: JSONValue = ["type": "string"]
        let strs: JSONValue = ["type": "array", "items": str]
        return ["type": "object", "properties": [
            "topic": str, "summary": str, "business_problems": strs, "technical_issues": strs, "project_updates": strs, "decisions": strs,
            "action_items": ["type": "array", "items": ["type": "object", "properties": ["task": str, "owner": str, "deadline": str],
                                                         "required": ["task", "owner", "deadline"]]],
            "risks": strs, "open_questions": strs, "kpis_and_numbers": strs, "systems_and_error_codes": strs, "disagreements": strs,
        ], "required": ["topic", "summary", "business_problems", "technical_issues", "project_updates", "decisions", "action_items",
                        "risks", "open_questions", "kpis_and_numbers", "systems_and_error_codes", "disagreements"]]
    }()

    static func decode(_ j: JSONValue) -> SegmentAnalysis {
        let strs: (String) -> [String] = { j[$0].arrayValue.compactMap(\.stringValue).filter { !$0.isEmpty } }
        return SegmentAnalysis(topic: j["topic"].stringValue ?? "", summary: j["summary"].stringValue ?? "",
                               businessProblems: strs("business_problems"), technicalIssues: strs("technical_issues"),
                               projectUpdates: strs("project_updates"), decisions: strs("decisions"),
                               actionItems: j["action_items"].arrayValue.map {
                                   Action(task: $0["task"].stringValue ?? "", owner: $0["owner"].stringValue ?? "Unassigned",
                                          deadline: $0["deadline"].stringValue ?? "Not set")
                               }.filter { !$0.task.isEmpty },
                               risks: strs("risks"), openQuestions: strs("open_questions"), kpisAndNumbers: strs("kpis_and_numbers"),
                               systemsAndErrorCodes: strs("systems_and_error_codes"), disagreements: strs("disagreements"))
    }
}

public struct ConversationAnalyzer: Sendable {
    let client: OllamaClient
    let model: String

    public init(client: OllamaClient, model: String) {
        self.client = client
        self.model = model
    }

    public func analyze(_ segment: [TranscriptEntry], meetingTitle: String) async throws -> SegmentAnalysis {
        let prompt = """
        Analyse this part of the meeting "\(meetingTitle)". Return JSON.
        - Only include what was actually said. Use "Unassigned"/"Not set" when an owner or deadline was not stated.
        - Decisions: only explicit agreements. Actions: only explicit assignments or volunteers. An action is never "done" just because it was discussed.
        - Keep numbers, KPIs, system names and error codes exactly as said.

        Transcript:
        \(MeetingAssistant.transcriptContext(segment, budgetCharacters: 8_000))
        """
        let request = ChatRequest(model: model, messages: [ChatMessage(role: .user, content: prompt)], think: false,
                                  options: GenerationOptions(temperature: 0.1, numCtx: GenerationOptions.sharedContext, numPredict: 900), keepAlive: "30m",
                                  format: SegmentAnalysis.schema)
        return SegmentAnalysis.decode(try JSONValue.decode(Data((try await client.chat(request).message?.content ?? "{}").utf8)))
    }

    /// Knowledge items derived from a segment (summary + problems + decisions + actions + technical + project).
    public static func knowledgeItems(_ a: SegmentAnalysis, segment: [TranscriptEntry], meeting: MeetingRecord) -> [KnowledgeItem] {
        let ids = segment.map(\.id)
        let offset = segment.first?.offset
        func item(_ category: KnowledgeCategory, _ kind: String, _ title: String, _ text: String) -> KnowledgeItem {
            var i = KnowledgeItem(category: category, kind: kind, meeting: meeting, title: title, text: text, provenance: "transcript")
            i.offset = offset
            i.relatedEntryIDs = ids
            i.numbers = a.kpisAndNumbers
            return i
        }
        var items: [KnowledgeItem] = []
        var summaryItem = item(.meeting, "conversation_segment", a.topic.isEmpty ? "Discussion" : a.topic, a.summary)
        summaryItem.detailJSON = String(data: (try? JSONEncoder().encode(a)) ?? Data(), encoding: .utf8)
        if !a.summary.isEmpty { items.append(summaryItem) }
        items += a.businessProblems.map { item(.problem, "problem", "Problem: \(a.topic)", $0) }
        items += a.technicalIssues.map { item(.technical, "technical", "Technical: \(a.topic)", $0) }
        items += a.projectUpdates.map { item(.project, "project", "Project update: \(a.topic)", $0) }
        items += a.decisions.map { item(.decisionAction, "decision", "Decision", $0) }
        items += a.actionItems.map { item(.decisionAction, "action", "Action (open)", "\($0.task) — owner: \($0.owner) — deadline: \($0.deadline)") }
        items += a.risks.map { item(.problem, "risk", "Risk", $0) }
        return items
    }
}
