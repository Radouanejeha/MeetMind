import Foundation

// MARK: - Settings (Settings → Communication & Meeting Behaviour)

/// How the agent talks and behaves in meetings. Stored inside `ListeningSettings`.
public struct CommunicationSettings: Codable, Sendable, Equatable {
    public enum Style: String, Codable, Sendable, CaseIterable, Identifiable {
        /// Natural, friendly-professional colleague (default).
        case conversational
        /// More formal business tone.
        case professional
        public var id: String { rawValue }
        public var title: String { self == .conversational ? "Professional & conversational" : "Formal professional" }
    }

    public enum Length: String, Codable, Sendable, CaseIterable, Identifiable {
        case concise, detailed
        public var id: String { rawValue }
        public var title: String { self == .concise ? "Concise" : "Detailed" }
    }

    public var style: Style = .conversational
    public var length: Length = .concise
    /// Analyse the discussion silently in the background (knowledge, problems, actions).
    public var backgroundAnalysis = true
    /// Understand what is shared in the Teams window (never camera/microphone indicators).
    public var screenUnderstanding = true
    /// Stop speaking immediately when someone says “stop” (or “<name>, stop”).
    public var stopOnRequest = true

    public init() {}
}

// MARK: - Intent

/// What a participant means (not just the words they use).
public enum ConversationalIntent: String, Sendable, CaseIterable {
    case audioCheck            // "Can you hear me?"
    case presenceCheck         // "Are you with us?"
    case understandingCheck    // "Does that make sense?"
    case agreementRequest      // "Do you agree?"
    case opinionRequest        // "What do you think?"
    case elaborationRequest    // "Can you elaborate?" / "Why do you think that?"
    case historyRequest        // "Didn't we discuss this last week?"
    case summaryRequest        // "Could you summarise?"
    case stopRequest           // "Stop, please."
    case topicChange           // "Let's move on."
    case openInvitation        // "Any thoughts?"
    case thanks
    case greeting
    case acknowledgement       // "OK", "I see", "Right"
    case question
    case statement

    /// Social exchanges answered instantly and naturally, without the language model.
    public var isSocial: Bool { [.audioCheck, .presenceCheck, .thanks, .greeting].contains(self) }
}

/// Classifies an utterance by its conversational meaning. General patterns, not a list of
/// fixed sentences: "can everyone hear me OK?", "am I coming through?" and "is my audio clear?"
/// are all audio checks.
public enum ConversationalIntentClassifier {
    static func normalize(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: #"[^a-z0-9' ]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    private static func matches(_ s: String, _ pattern: String) -> Bool {
        s.range(of: pattern, options: .regularExpression) != nil
    }

    public static func classify(_ text: String) -> ConversationalIntent {
        let s = normalize(text)
        guard !s.isEmpty else { return .statement }
        let words = s.split(separator: " ").count

        if words <= 7, matches(s, #"^((ok|okay|alright|sorry|thanks|thank you|please|right)\s+)*(stop|stop (it|there|now|talking|speaking|please)|please stop|that's enough|that is enough|enough|hold on|hang on|wait|pause|be quiet|quiet|shush|no stop)( please| now| thanks| thank you| for now| there)*$"#) {
            return .stopRequest
        }
        if matches(s, #"\b(can|could|do)( you| everyone| everybody| you all| you guys| anyone| people)? hear me\b|\bcan you hear (us|me)\b|\bam i (audible|coming through|breaking up)\b|\bis my (audio|voice|sound|mic|microphone) (ok|okay|working|clear|good|coming through)\b|\bhow'?s my (audio|sound|voice)\b|\bhear me (ok|okay|alright|now|clearly)\b"#) {
            return .audioCheck
        }
        if matches(s, #"\bare you (with us|there|still there|still with us|following|listening|here|on the call|awake)\b|^(you there|still there)\b"#) {
            return .presenceCheck
        }
        if matches(s, #"\b(does (that|this|it) make sense|is (that|this) clear|are we clear|do you (understand|follow)|with me so far|you follow)\b"#) {
            return .understandingCheck
        }
        if words <= 6, matches(s, #"^((ok|okay|great|perfect|lovely|brilliant|excellent)\s+)?(thanks|thank you|cheers|much appreciated)( very much| so much| a lot)?( \w+)?$"#) {
            return .thanks
        }
        if words <= 5, matches(s, #"^(hi|hello|hey|good (morning|afternoon|evening))( everyone| all| there| team| guys| folks)?( \w+)?$"#) {
            return .greeting
        }
        if matches(s, #"\b(elaborate|expand on|explain (that|this|it|further|more|why)|tell (me|us) more|more detail|go deeper|dig deeper|what do you mean|why do you (think|say) (that|so)|why is that|why so|can you clarify|in what way|how so|what makes you (think|say))\b"#) {
            return .elaborationRequest
        }
        if matches(s, #"\b(last (week|meeting|time|month|call|session)|previous (meeting|discussion|session|call)|(did|didn't|have|haven't) we (already )?(discuss|talk about|cover|decide|agree)|earlier meeting|historical|history of|in the past|we discussed|we talked about)\b"#) {
            return .historyRequest
        }
        if matches(s, #"\b(summari[sz]e|recap|sum up|summary of|where are we)\b"#) { return .summaryRequest }
        if matches(s, #"\b(do|would|don't) you agree\b|\bare you (ok|okay|fine|happy|comfortable) with (that|this)\b|\bwould you go along\b|\bagree or not\b"#) {
            return .agreementRequest
        }
        if matches(s, #"\b(what do you think|what's your (view|opinion|take|recommendation|position)|what is your (view|opinion|take|recommendation)|your thoughts|how do you see|what would you (do|suggest|recommend)|do you think|what do you suggest|what do you recommend|your recommendation|your opinion)\b"#) {
            return .opinionRequest
        }
        if matches(s, #"\b(let's move on|moving on|move on to|next (topic|item|point|slide|agenda)|let's (go to|turn to|switch to|look at the next)|on to the next)\b"#) {
            return .topicChange
        }
        if matches(s, #"^(any|anyone|anybody) (thoughts|questions|comments|ideas|input|objections|concerns|feedback|other (questions|points|business))\b|^anything else\b"#) {
            return .openInvitation
        }
        if words <= 3, matches(s, #"^(ok|okay|right|sure|i see|got it|fine|alright|great|perfect|good|yes|yeah|yep|no|nope|understood|makes sense|fair enough|cool|nice|exactly|true|agreed)( \w+)?$"#) {
            return .acknowledgement
        }
        return QuestionDetector.isQuestionOrRequest(text) ? .question : .statement
    }
}

// MARK: - Who a question is meant for

public enum AddressingContext {
    static let notNames: Set<String> = [
        "okay", "ok", "yes", "yeah", "no", "so", "well", "right", "now", "sorry", "thanks", "please", "actually", "also",
        "anyway", "guys", "everyone", "everybody", "team", "folks", "look", "listen", "alright", "hi", "hello", "hey", "and",
        "but", "great", "perfect", "good", "sure", "fine", "then", "first", "second", "finally", "honestly", "basically",
        "obviously", "again", "wait", "oh", "um", "uh", "yep", "nope", "cool", "nice", "true", "exactly", "agreed",
    ]

    /// The utterance is addressed to another person by name ("Sara, what do you think?" or
    /// "…what do you think, Sara?").
    public static func isAddressedToSomeoneElse(_ text: String, agentNames: [String]) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let agent = Set(agentNames.map { $0.lowercased() })
        func isPersonName(_ word: Substring) -> Bool {
            let w = word.lowercased()
            return word.first?.isUppercase == true && !notNames.contains(w) && !agent.contains(w) && w.count >= 2
        }
        if let m = t.range(of: #"^(?:(?:hey|ok|okay|so|and|right)\s+)?([A-Z][\p{L}'-]+),"#, options: .regularExpression) {
            let word = t[m].split(whereSeparator: { $0 == " " || $0 == "," }).last ?? ""
            if isPersonName(word) { return true }
        }
        if let m = t.range(of: #",\s*([A-Z][\p{L}'-]+)\s*[?.!]*$"#, options: .regularExpression) {
            let word = t[m].trimmingCharacters(in: CharacterSet(charactersIn: ",?.! "))
            if isPersonName(Substring(word)) { return true }
        }
        return false
    }

    /// A question that plausibly continues the conversation with the agent (follow-up).
    public static func continuesInteraction(_ text: String, intent: ConversationalIntent) -> Bool {
        switch intent {
        case .elaborationRequest, .agreementRequest, .opinionRequest, .understandingCheck, .historyRequest, .summaryRequest,
             .audioCheck, .presenceCheck:
            return true
        case .question:
            let s = ConversationalIntentClassifier.normalize(text)
            return s.range(of: #"\b(you|your|yours)\b|^(and|so|but|then|what about|how about|why|ok so|okay so)\b|\b(that|this|it|those|these|them|the other|the same)\b"#,
                           options: .regularExpression) != nil
        default:
            return false
        }
    }
}

// MARK: - Audio awareness

/// How well the agent actually receives someone's voice (from the audio itself — never from
/// Teams microphone icons or device settings).
public enum HearingQuality: String, Sendable {
    case clear, unclear, notReceiving
}

public struct AudioAwareness: Sendable {
    private var last: [TranscriptSource: (at: Date, quality: HearingQuality)] = [:]
    /// Without any audio from a source for this long, we are not receiving it.
    public var staleAfter: TimeInterval = 30

    public init() {}

    /// Quality of one transcribed utterance.
    public static func assess(text: String, noSpeechProbability: Double?, durationSeconds: TimeInterval) -> HearingQuality {
        let words = text.split(whereSeparator: { $0.isWhitespace }).count
        guard words > 0 else { return .notReceiving }
        if let p = noSpeechProbability, p >= 0.6 { return .unclear }
        // Lots of audio but few recognisable words: the voice is breaking up.
        if durationSeconds >= 2.5, Double(words) / durationSeconds < 0.5 { return .unclear }
        if text.contains("...") || text.contains("…") { return words < 4 ? .unclear : .clear }
        return .clear
    }

    public mutating func record(_ source: TranscriptSource, text: String, noSpeechProbability: Double?, durationSeconds: TimeInterval, at now: Date) {
        last[source] = (now, Self.assess(text: text, noSpeechProbability: noSpeechProbability, durationSeconds: durationSeconds))
    }

    public func quality(for source: TranscriptSource, at now: Date) -> HearingQuality {
        guard let l = last[source], now.timeIntervalSince(l.at) <= staleAfter else { return .notReceiving }
        return l.quality
    }
}

// MARK: - Instant natural replies to social exchanges

public enum SocialResponder {
    /// A short natural reply, or nil when the language model should answer.
    public static func reply(to intent: ConversationalIntent, hearing: HearingQuality, variant: Int = 0) -> String? {
        func pick(_ options: [String]) -> String { options[abs(variant) % options.count] }
        switch intent {
        case .audioCheck:
            switch hearing {
            case .clear: return pick(["Yes, loud and clear.", "Yes, I can hear you clearly.", "Yes, we can hear you."])
            case .unclear: return pick(["I can hear you, but you're breaking up a little.", "I can hear you, but it's a bit choppy."])
            case .notReceiving: return "Sorry, I can't hear you at the moment. Could you try again?"
            }
        case .presenceCheck: return pick(["Yes, I'm following.", "Yes, I'm here and following.", "Yes, I'm with you."])
        case .thanks: return pick(["You're welcome.", "Happy to help.", "No problem."])
        case .greeting: return pick(["Hi, good to be here.", "Hello everyone.", "Hi there."])
        default: return nil
        }
    }
}

// MARK: - Natural response generation (communication layer)

/// Turns internal analysis into what a colleague would say: conclusions, not processes.
public enum NaturalResponseGenerator {
    public static func communicationRules(_ s: CommunicationSettings, spoken: Bool) -> String {
        if spoken { return spokenRules(s) }
        let tone = s.style == .conversational
            ? "natural, direct, friendly-professional English, like an experienced colleague"
            : "clear, formal business English, still natural and never stiff"
        let length = s.length == .concise
            ? "Simple question: one or two sentences. Explanation: two to four short sentences with the key reasoning. Go into depth only when someone asks for detail or a full analysis."
            : "Give a complete explanation with the key findings, reasoning and a recommendation, while staying focused. Give a full report only when asked."
        return """
        How you communicate (you are a well-prepared business analyst colleague in this meeting, not a reporting tool):
        - Speak in \(tone).
        - Share conclusions, not your process. Never describe how you obtained information: do not mention transcripts, OCR, screen captures, screenshots, image analysis, databases, searches, "my analysis", "my model" or "the data provided". Refer to content naturally: "looking at this dashboard…", "the figures here suggest…", "we discussed this last time…".
        - Do not start with or mention timestamps, slide numbers, file names or meeting dates unless someone asks where something came from or it matters for traceability.
        - Never comment on anyone's camera, microphone or mute status, and never give disclaimers about devices, access, permissions or your scope.
        - Do not repeat the question. No long introductions. Avoid filler like "Certainly", "Absolutely", "Of course", "Great question", "Based on my analysis", "According to the available data". Never say "As an AI".
        - Keep the qualifications that matter: say what is confirmed, what is your interpretation and what still needs checking. Never present a hypothesis as a fact.
        - Contribute like an analyst: identify the real problem and its business impact, connect it to earlier discussion, point out missing information, and suggest a practical next step.
        - Disagree respectfully when the evidence warrants it ("I'd be slightly cautious about that", "the figures don't fully support that").
        - Resolve references such as "that" or "the other system" from the recent conversation; ask for clarification only if it is genuinely ambiguous.
        - Length: \(length)
        \(spoken ? "- This will be spoken aloud: start with the key point in a short first sentence (under 15 words), then keep every sentence short (under 22 words), as people talk. No markdown, lists, tables, emojis or citation labels; write numbers the way people say them." : "")
        """
    }

    /// Compact rules for spoken answers: every prompt token adds latency before the first word.
    static func spokenRules(_ s: CommunicationSettings) -> String {
        let tone = s.style == .conversational ? "natural, friendly-professional English" : "clear, formal business English"
        let length = s.length == .concise ? "Usually one to three short sentences; more only if asked for detail." : "A few short sentences with findings, reasoning and a recommendation."
        return """
        You are speaking in the meeting as a business analyst colleague, in \(tone).
        - Conclusion first, in a short first sentence; keep every sentence short. \(length)
        - Never describe how you know things (transcript, OCR, screen capture, database, "my analysis"); refer to content naturally ("looking at this dashboard", "we discussed this last time").
        - No timestamps, slide numbers or dates unless asked. Never comment on anyone's camera or microphone, and no disclaimers about access or scope.
        - No filler ("Certainly", "Great question", "Based on my analysis"), never "As an AI", don't repeat the question.
        - Say what is confirmed and what still needs checking; never state a hypothesis as fact. Disagree respectfully when the evidence warrants.
        - No markdown, lists or labels in the spoken text; say numbers naturally.
        """
    }

    /// Extra guidance for what the participant actually wants.
    public static func guidance(for intent: ConversationalIntent) -> String? {
        switch intent {
        case .opinionRequest: "They want your view: answer in the first person (\"I think…\", \"I'd…\"), take a clear position and give the main reason."
        case .agreementRequest: "They want your position: start with it (yes / broadly yes / not entirely), then the one point that matters most."
        case .elaborationRequest: "This continues your previous answer: expand on it with the reasoning or evidence behind it, without repeating it."
        case .understandingCheck: "Confirm briefly and naturally; add one point only if something is genuinely unclear."
        case .historyRequest: "Answer from previous meetings: what was discussed, what was decided and what is still open. Mention when it was only if useful."
        case .summaryRequest: "Summarise the discussion so far in a few natural sentences: the main points, decisions and open items."
        case .openInvitation: "Contribute one genuinely relevant point or question briefly, or say you have nothing to add."
        default: nil
        }
    }

    /// Safety net after generation: removes process narration, leading timestamps and filler
    /// the model may still produce. The wording itself comes from the rules above.
    public static func polish(_ text: String) -> String {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let rules: [(String, String)] = [
            (#"\s*\[\d{1,2}:\d{2}(?::\d{2})?\]"#, ""),                                                        // [12:43]
            (#"(?im)^(at|around|by)\s+\d{1,2}:\d{2}(\s*[ap]\.?m\.?)?,?\s*"#, ""),                              // "At 12:43, …"
            (#"(?i)\bas an ai( language model| assistant)?,?\s*"#, ""),
            (#"(?im)^(based on|according to|from|using) (my|the) (own )?(analysis|ocr( analysis| text)?|screen ?(capture|shot)s?|transcript|rag( database)?|knowledge base|data provided( to me)?|available data|retrieved (documents|context|information)|image analysis|vision model)[^,.]*,\s*"#, ""),
            (#"(?i)\s*\b(based on|according to) my (analysis|ocr analysis|screen capture)\b,?"#, ""),
            (#"(?i)(^|(?<=[.!?]\s))I (have|'ve) (now )?(analy[sz]ed|processed|detected|extracted|reviewed|captured|scanned)[^.!?]*(transcript|screen|ocr|text|data|capture|image)[^.!?]*[.!?]\s*"#, ""),
            (#"(?i)(^|(?<=[.!?]\s))I am (now )?(processing|analy[sz]ing)[^.!?]*[.!?]\s*"#, ""),
            (#"(?i)^(certainly|absolutely|of course|great question|sure thing|good question)[,.!]\s+(?=\S)"#, ""),
        ]
        for (pattern, template) in rules {
            t = t.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }
        t = t.replacingOccurrences(of: #"[ \t]+([.,;:!?])"#, with: "$1", options: .regularExpression)
        t = t.replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = t.first, first.isLowercase { t = first.uppercased() + t.dropFirst() }
        return t.isEmpty ? text.trimmingCharacters(in: .whitespacesAndNewlines) : t
    }
}

// MARK: - Streaming speech delivery

/// Splits a growing model output into speakable pieces as soon as each sentence is complete.
/// The first piece is released at the first sentence end so the voice starts immediately;
/// later pieces group short sentences to keep a natural rhythm.
public struct SentenceStreamer: Sendable {
    private var emitted = 0          // characters of the full text already released
    public var minimumFirst = 12
    public var minimumLater = 40

    public init() {}

    public mutating func feed(_ full: String) -> [String] {
        var pieces: [String] = []
        while true {
            let chars = Array(full)
            guard emitted < chars.count else { break }
            let minimum = emitted == 0 ? minimumFirst : minimumLater
            var cut: Int?
            var i = emitted
            while i < chars.count - 1 {
                let c = chars[i]
                if (c == "." || c == "!" || c == "?" || c == "\n"), chars[i + 1].isWhitespace, i + 1 - emitted >= minimum,
                   !Self.isAbbreviation(chars, endingAt: i) {
                    cut = i + 1
                    break
                }
                i += 1
            }
            guard let end = cut else { break }
            let piece = String(chars[emitted..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            emitted = end
            if !piece.isEmpty { pieces.append(piece) }
        }
        return pieces
    }

    /// Whatever is left when generation ends.
    public mutating func finish(_ full: String) -> String? {
        let chars = Array(full)
        guard emitted < chars.count else { return nil }
        let rest = String(chars[emitted...]).trimmingCharacters(in: .whitespacesAndNewlines)
        emitted = chars.count
        return rest.isEmpty ? nil : rest
    }

    static func isAbbreviation(_ chars: [Character], endingAt i: Int) -> Bool {
        guard chars[i] == "." else { return false }
        var j = i - 1
        var word = ""
        while j >= 0, chars[j].isLetter { word = String(chars[j]) + word; j -= 1 }
        return ["e.g", "i.e", "g", "e", "vs", "etc", "mr", "mrs", "dr", "approx"].contains(word.lowercased()) && word.count <= 6
    }
}
