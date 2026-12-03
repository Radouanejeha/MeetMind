import Foundation

/// Lightweight, local pre-classification of a screen from its OCR text, used to decide whether
/// the (expensive) vision model is worth calling.
public enum ScreenContentClassifier {
    public enum Category: String, Sendable, Codable, CaseIterable {
        case slide, spreadsheet, dashboard, document, chart, code, log, errorMessage = "error_message", diagram
        case application, videoCall = "video_call", empty

        /// Only the bare call view (participants and buttons, nothing shared) is skipped; sparse
        /// slides and charts are still read by the vision model.
        public var worthAnalysing: Bool { self != .videoCall }
    }

    public static func classify(_ ocr: String) -> Category {
        let lines = ocr.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let words = ocr.split(whereSeparator: { $0.isWhitespace }).count
        let lower = ocr.lowercased()
        guard words >= 3 else { return .empty }
        let numericTokens = ocr.split(whereSeparator: { $0.isWhitespace }).filter { $0.contains(where: \.isNumber) }.count
        let numericRatio = Double(numericTokens) / Double(max(words, 1))
        let shortLines = lines.filter { $0.count < 25 }.count
        // A Teams lobby / pre-join page shows nothing shared (and its camera/mic status is never reported).
        if ScreenSources.isLobbyPage(ocr) && words < 80 { return .videoCall }
        let dashboardLike = lower.contains("dashboard") || lower.contains("kpi") || (numericRatio > 0.2 && lower.contains("%"))
        if !dashboardLike, lower.contains("exception") || lower.contains("error:") || lower.contains("traceback") || lower.contains("failed with")
            || lower.contains("stack trace") || lower.contains("[error]") {
            return lower.contains("[info]") || lower.contains("[warn") || ocr.range(of: #"\d{2}:\d{2}:\d{2}"#, options: .regularExpression) != nil ? .log : .errorMessage
        }
        if ocr.range(of: #"\b(func|class|def|import|return|public|private)\b"#, options: .regularExpression) != nil && lower.contains("{") { return .code }
        // Teams/Zoom gallery: names and controls only. The call UI's own words are not counted as
        // content, so a slide with little text inside the Teams window is still analysed.
        let uiWords: Set<String> = ["mute", "unmute", "leave", "raise", "hand", "camera", "mic", "microphone", "participants", "people", "chat",
                                    "share", "sharing", "react", "reactions", "more", "view", "apps", "rooms", "record", "recording", "join",
                                    "meeting", "teams", "microsoft", "you're", "presenting", "stop", "presenter", "spotlight", "pin", "breakout",
                                    "notes", "whiteboard", "captions", "settings", "audio", "video", "call", "end"]
        let tokens = lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" }).map(String.init)
        let contentWords = tokens.filter { $0.count > 2 && !uiWords.contains($0) }.count
        if contentWords < 8, uiWords.intersection(tokens).count >= 3 {
            return .videoCall
        }
        if numericRatio > 0.35 && lines.count > 8 { return lower.contains("kpi") || lower.contains("dashboard") ? .dashboard : .spreadsheet }
        if lower.contains("kpi") || lower.contains("dashboard") || (numericRatio > 0.2 && lower.contains("%")) { return .dashboard }
        if ["→", "->", "api", "gateway", "service", "database", "server"].filter({ lower.contains($0) }).count >= 3 && shortLines > lines.count / 2 { return .diagram }
        if lines.count <= 14 && shortLines >= lines.count / 2 { return .slide }
        if words > 150 { return .document }
        return .application
    }

    /// Words of two OCR snapshots in common (0…1). Used to skip re-analysing unchanged content
    /// (e.g. a slide with a blinking cursor or a moving mouse).
    public static func textOverlap(_ a: String, _ b: String) -> Double { MeetingKnowledgeStore.similarity(a, b) }
}

/// Structured understanding of one shared screen.
public struct ScreenInsight: Codable, Sendable, Hashable {
    public var screenTitle: String
    public var contentType: String
    public var mainSubject: String
    public var keyInformation: [String]
    public var importantFigures: [String]
    public var observedTrends: [String]
    public var identifiedProblems: [String]
    public var questionsRaised: [String]
    public var businessImpact: String
    public var recommendedInvestigations: [String]

    /// Short text for the transcript and RAG embedding.
    public var summary: String {
        var parts = ["\(screenTitle) (\(contentType)): \(mainSubject)."]
        if !keyInformation.isEmpty { parts.append("Key information: " + keyInformation.joined(separator: "; ") + ".") }
        if !importantFigures.isEmpty { parts.append("Figures: " + importantFigures.joined(separator: "; ") + ".") }
        if !observedTrends.isEmpty { parts.append("Trends: " + observedTrends.joined(separator: "; ") + ".") }
        if !identifiedProblems.isEmpty { parts.append("Problems: " + identifiedProblems.joined(separator: "; ") + ".") }
        return parts.joined(separator: " ")
    }

    static let schema: JSONValue = {
        let str: JSONValue = ["type": "string"]
        let strs: JSONValue = ["type": "array", "items": str]
        return ["type": "object", "properties": [
            "screen_title": str, "content_type": str, "main_subject": str, "key_information": strs, "important_figures": strs,
            "observed_trends": strs, "identified_problems": strs, "questions_raised": strs, "business_impact": str,
            "recommended_investigations": strs,
        ], "required": ["screen_title", "content_type", "main_subject", "key_information", "important_figures", "observed_trends",
                        "identified_problems", "questions_raised", "business_impact", "recommended_investigations"]]
    }()

    static func decode(_ j: JSONValue) -> ScreenInsight {
        let strs: (String) -> [String] = { j[$0].arrayValue.compactMap(\.stringValue).filter { !$0.isEmpty } }
        return ScreenInsight(screenTitle: j["screen_title"].stringValue ?? "Shared screen", contentType: j["content_type"].stringValue ?? "screen",
                             mainSubject: j["main_subject"].stringValue ?? "", keyInformation: strs("key_information"),
                             importantFigures: strs("important_figures"), observedTrends: strs("observed_trends"),
                             identifiedProblems: strs("identified_problems"), questionsRaised: strs("questions_raised"),
                             businessImpact: j["business_impact"].stringValue ?? "", recommendedInvestigations: strs("recommended_investigations"))
    }
}

public extension ScreenAnalyzer {
    /// Structured analysis with the local vision model, grounded by OCR and the recent discussion.
    func analyze(jpeg: Data, ocrText: String, category: ScreenContentClassifier.Category,
                 recentDiscussion: String? = nil, previousScreen: String? = nil) async throws -> ScreenInsight {
        var prompt = """
        You are analysing a screen shared in a business meeting (pre-classified as: \(category.rawValue)).
        Return JSON. Rules:
        - Describe only what is visible. Copy figures exactly (use the OCR text to read them). Visual estimates are not verified numbers.
        - "important_figures": exact values with their labels, e.g. "Failure rate October: 2.12%".
        - "observed_trends" and "identified_problems": only if visible or clearly stated on screen.
        - "questions_raised" and "recommended_investigations": what a business analyst would check next.
        - "business_impact": one sentence, or "" if it cannot be assessed.
        - Ignore the video-call interface: participant tiles and names, camera, microphone and mute icons, toolbars and chat. Never report anyone's camera or microphone status.
        """
        if !ocrText.isEmpty { prompt += "\n\nOCR text (may contain errors):\n\(ocrText.prefix(3_000))" }
        if let previousScreen, !previousScreen.isEmpty { prompt += "\n\nPrevious screen in this meeting (for comparison): \(previousScreen.prefix(600))" }
        if let recentDiscussion, !recentDiscussion.isEmpty { prompt += "\n\nWhat was being discussed:\n\(recentDiscussion.prefix(1_500))" }
        // Structured output occasionally comes back truncated or malformed: retry once with more
        // room, then fall back to a plain description so the screen is never treated as empty.
        for budget in [1_200, 2_000] {
            let request = ChatRequest(model: model, messages: [ChatMessage(role: .user, content: prompt, images: [jpeg.base64EncodedString()])],
                                      think: false, options: GenerationOptions(temperature: 0.1, numCtx: GenerationOptions.sharedContext, numPredict: budget),
                                      keepAlive: "30m", format: ScreenInsight.schema)
            let content = try await client.chat(request).message?.content ?? ""
            if let json = try? JSONValue.decode(Data(content.utf8)) { return ScreenInsight.decode(json) }
        }
        let text = try await describe(jpeg: jpeg, ocrText: ocrText)
        guard !text.isEmpty else { throw OllamaError.decoding("empty screen description") }
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " -•*")) }.filter { !$0.isEmpty }
        return ScreenInsight(screenTitle: lines.first.map { String($0.prefix(80)) } ?? "Shared screen", contentType: category.rawValue,
                             mainSubject: lines.first ?? "", keyInformation: Array(lines.dropFirst().prefix(8)), importantFigures: [],
                             observedTrends: [], identifiedProblems: [], questionsRaised: [], businessImpact: "", recommendedInvestigations: [])
    }
}
