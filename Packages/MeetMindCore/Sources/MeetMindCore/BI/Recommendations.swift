import Foundation

public struct Hypothesis: Sendable, Codable, Hashable {
    public let statement: String
    public let supportingEvidence: String
    public let howToVerify: String
}

public struct Recommendation: Sendable, Codable, Hashable, Identifiable {
    public var id: String { title }
    public let title: String
    public let rationale: String
    public let expectedBenefit: String
    public let complexity: String
    public let risk: String
    public let dependencies: String
    public let businessImpact: Int
    public let feasibility: Int
    public let urgency: Int
    public let riskLevel: Int

    /// Deterministic ranking score (higher first): impact × urgency × feasibility ÷ risk.
    public var score: Double { Double(businessImpact * urgency * feasibility) / Double(max(1, riskLevel)) }
}

public struct AnalysisNarrative: Sendable, Codable {
    public let problemStatement: String
    public let confirmedFindings: [String]
    public let hypotheses: [Hypothesis]
    public let fiveWhys: [String]
    public let fishbone: [String: [String]]
    public let recommendations: [Recommendation]
    public let nextSteps: [String]
    public let missingInformation: [String]
    public let executiveSummary: String
    /// Figures in the narrative that do not appear in the computed results.
    public var unverifiedFigures: [String]

    public var rankedRecommendations: [Recommendation] { recommendations.sorted { $0.score > $1.score } }
}

/// Interprets computed results with the local LLM (structured JSON output). The LLM is told it
/// may only use the provided figures; a numeric grounding check flags any figure it introduces.
public struct RecommendationEngine: Sendable {
    let client: OllamaClient
    let model: String
    let thinking: Bool?

    public init(client: OllamaClient, model: String, thinking: Bool?) {
        self.client = client
        self.model = model
        self.thinking = thinking
    }

    static let schema: JSONValue = {
        let str: JSONValue = ["type": "string"]
        let strs: JSONValue = ["type": "array", "items": str]
        let score: JSONValue = ["type": "integer", "minimum": 1, "maximum": 5]
        return [
            "type": "object",
            "properties": [
                "problem_statement": str, "executive_summary": str, "confirmed_findings": strs,
                "hypotheses": ["type": "array", "items": ["type": "object", "properties": [
                    "statement": str, "supporting_evidence": str, "how_to_verify": str],
                    "required": ["statement", "supporting_evidence", "how_to_verify"]]],
                "five_whys": strs,
                "fishbone": ["type": "object", "properties": ["people": strs, "process": strs, "technology": strs,
                                                              "data": strs, "environment": strs, "third_parties": strs]],
                "recommendations": ["type": "array", "items": ["type": "object", "properties": [
                    "title": str, "rationale": str, "expected_benefit": str, "complexity": ["type": "string", "enum": ["low", "medium", "high"]],
                    "risk": str, "dependencies": str, "business_impact": score, "feasibility": score, "urgency": score, "risk_level": score],
                    "required": ["title", "rationale", "expected_benefit", "complexity", "risk", "dependencies",
                                 "business_impact", "feasibility", "urgency", "risk_level"]]],
                "next_steps": strs, "missing_information": strs,
            ],
            "required": ["problem_statement", "executive_summary", "confirmed_findings", "hypotheses", "five_whys", "fishbone",
                         "recommendations", "next_steps", "missing_information"],
        ]
    }()

    public func analyze(_ result: InvestigationResult, knowledge: String? = nil, meetingContext: String? = nil) async throws -> AnalysisNarrative {
        let system = ChatService.systemPrompt + """

        You are writing a root cause analysis for business stakeholders.
        STRICT RULES:
        - Use ONLY the figures listed under COMPUTED RESULTS. Do not calculate, estimate or invent any other number, date or percentage.
        - "confirmed_findings" may only restate computed results.
        - Possible causes go in "hypotheses" (never present them as confirmed). Correlation is not causation.
        - Each hypothesis must say how to verify it.
        - Recommendations must be practical, scored 1–5 for business impact, feasibility, urgency and risk level (5 = highest).
        - List information you would need but do not have in "missing_information".
        """
        var user = "PROBLEM RAISED: \(result.request.problemStatement)\n\nCOMPUTED RESULTS (Python, source: \(result.request.dataset.sourceName)):\n\(result.evidenceText)\n"
        if let knowledge, !knowledge.isEmpty { user += "\nINTERNAL DOCUMENTATION (may explain causes; cite the document name):\n\(knowledge)\n" }
        if let meetingContext, !meetingContext.isEmpty { user += "\nMEETING DISCUSSION:\n\(meetingContext)\n" }
        let request = ChatRequest(model: model, messages: [ChatMessage(role: .system, content: system), ChatMessage(role: .user, content: user)],
                                  think: thinking, options: GenerationOptions(temperature: 0.2, numCtx: GenerationOptions.sharedContext, numPredict: 2_500),
                                  keepAlive: "30m", format: Self.schema)
        let response = try await client.chat(request)
        let json = try JSONValue.decode(Data((response.message?.content ?? "{}").utf8))
        var narrative = Self.narrative(from: json)
        let allowed = result.evidenceText + "\n" + (knowledge ?? "") + "\n" + result.request.problemStatement + "\n" + (meetingContext ?? "")
        narrative.unverifiedFigures = NumericGrounding.unverified(in: Self.allText(narrative), allowedText: allowed)
        return narrative
    }

    static func narrative(from j: JSONValue) -> AnalysisNarrative {
        let strings: (JSONValue) -> [String] = { $0.arrayValue.compactMap(\.stringValue) }
        return AnalysisNarrative(
            problemStatement: j["problem_statement"].stringValue ?? "",
            confirmedFindings: strings(j["confirmed_findings"]),
            hypotheses: j["hypotheses"].arrayValue.map {
                Hypothesis(statement: $0["statement"].stringValue ?? "", supportingEvidence: $0["supporting_evidence"].stringValue ?? "",
                           howToVerify: $0["how_to_verify"].stringValue ?? "")
            },
            fiveWhys: strings(j["five_whys"]),
            fishbone: j["fishbone"].objectValue.mapValues(strings).filter { !$0.value.isEmpty },
            recommendations: j["recommendations"].arrayValue.map {
                Recommendation(title: $0["title"].stringValue ?? "", rationale: $0["rationale"].stringValue ?? "",
                               expectedBenefit: $0["expected_benefit"].stringValue ?? "", complexity: $0["complexity"].stringValue ?? "",
                               risk: $0["risk"].stringValue ?? "", dependencies: $0["dependencies"].stringValue ?? "",
                               businessImpact: $0["business_impact"].intValue ?? 3, feasibility: $0["feasibility"].intValue ?? 3,
                               urgency: $0["urgency"].intValue ?? 3, riskLevel: $0["risk_level"].intValue ?? 3)
            },
            nextSteps: strings(j["next_steps"]), missingInformation: strings(j["missing_information"]),
            executiveSummary: j["executive_summary"].stringValue ?? "", unverifiedFigures: [])
    }

    static func allText(_ n: AnalysisNarrative) -> String {
        var parts: [String] = [n.problemStatement, n.executiveSummary]
        parts.append(contentsOf: n.confirmedFindings)
        for h in n.hypotheses { parts.append(h.statement); parts.append(h.supportingEvidence) }
        parts.append(contentsOf: n.fiveWhys)
        for r in n.recommendations { parts.append(r.title); parts.append(r.rationale); parts.append(r.expectedBenefit) }
        parts.append(contentsOf: n.nextSteps)
        return parts.joined(separator: "\n")
    }
}

/// Flags figures in generated text that are not present in the source evidence.
public enum NumericGrounding {
    static let pattern = try! NSRegularExpression(pattern: #"(?<![\w.])\d+(?:[.,]\d+)*\s?%?"#)

    static func numbers(in text: String) -> [String] {
        pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range, in: text).map { String(text[$0]).replacingOccurrences(of: " ", with: "") }
        }
    }

    static func normalized(_ token: String) -> Double? {
        Double(token.replacingOccurrences(of: "%", with: "").replacingOccurrences(of: ",", with: ""))
    }

    public static func unverified(in generated: String, allowedText: String) -> [String] {
        let allowed = Set(numbers(in: allowedText).compactMap(normalized))
        var flagged: [String] = []
        for token in numbers(in: generated) {
            guard let value = normalized(token) else { continue }
            if value <= 10, !token.contains("."), !token.contains("%") { continue } // small counts ("5 whys", "3 steps", ranks)
            if (1900...2100).contains(value), !token.contains("%") { continue }       // years
            let ok = allowed.contains { abs($0 - value) < 0.006 || abs($0 - value) / max(abs(value), 1e-9) < 0.003 }
            if !ok, !flagged.contains(token) { flagged.append(token) }
        }
        return flagged
    }
}
