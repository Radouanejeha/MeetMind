import Foundation

/// Listening behaviour configured by the user (Voice & Speech → Listening).
public struct ListeningSettings: Codable, Sendable, Equatable {
    /// Core Audio UID of the preferred microphone; `nil` = system default.
    public var inputDeviceUID: String?
    /// The name participants use to address the agent ("MeetMind, …", "Nora, …").
    public var agentName = "MeetMind"
    /// Other ways speech recognition may write the name (e.g. "Norah", "Nora's").
    public var alternateNames: [String] = []

    /// Every accepted spelling of the agent's name.
    public var nameVariants: [String] { WakeWord.variants(for: agentName, extra: alternateNames) }
    public var echoCancellation = true
    /// 0.5 (less sensitive, ignores distant voices) … 2.0 (picks up quiet speech).
    public var vadSensitivity = 1.0
    /// Silence that ends an utterance.
    public var endOfTurnSilenceMs = 800
    /// Waits for the rest of a sentence that was cut off ("…and the").
    public var smartTurnDetection = true
    /// Off by default: MeetMind finishes its answer even when someone else talks.
    public var bargeIn = false
    /// Sustained speech needed to interrupt the agent (filters coughs and clicks).
    public var bargeInMinimumMs = 350
    public var requireWakeWord = true
    /// After an answer, follow-up questions from the same speaker need no wake word.
    public var followUpWindowSeconds = 15
    /// Questions not addressed to MeetMind are answered on screen only (never spoken).
    /// Off by default: silent observer never responds to ordinary conversation.
    public var textAnswersForUnaddressedQuestions = false
    /// The operator's own questions (microphone) are answered without the wake word.
    /// Off by default: use the wake word or ⌥⌘Space instead.
    public var speakAnswersToMyQuestions = false

    // MARK: Speaking policy (silent by default)
    /// Silent observer: MeetMind never speaks unless it is explicitly addressed or asked.
    public var silentByDefault = true
    /// Detect questions/invitations addressed to MeetMind ("MeetMind, what do you think?").
    public var directQuestionDetection = true
    /// Answer aloud when someone addresses MeetMind directly (otherwise the answer is text-only).
    public var speakWhenAddressed = true
    /// Show answers as text only, never speak.
    public var textOnlyResponses = false
    /// Master switch for voice output in meetings.
    public var voiceResponses = true
    /// Follow-up questions within an active interaction need no wake word.
    public var followUpContext = true
    /// Finish the current answer even when people talk over it (only the user can stop it).
    public var completeWhenInterrupted = true

    /// Communication & Meeting Behaviour (style, length, background analysis, stop on request).
    public var communication = CommunicationSettings()

    /// True when an answer triggered by direct addressing may be spoken.
    public var mayVoiceAnswers: Bool { voiceResponses && speakWhenAddressed && !textOnlyResponses }

    public init() {}
}

/// Where a request to MeetMind came from, in speaking-priority order (lower = more urgent).
public enum RequestPriority: Int, Sendable, Comparable, Codable {
    case userRequest = 1          // ⌥⌘Space / typed by the operator
    case directQuestion = 2       // "MeetMind, what is the root cause?"
    case invitation = 3           // "MeetMind, give us your opinion"
    case followUp = 4             // within an active interaction
    public static func < (a: RequestPriority, b: RequestPriority) -> Bool { a.rawValue < b.rawValue }
}

/// What the agent is doing (shown in the floating panel).
public enum AgentState: String, Sendable {
    case silentObserver = "SILENT OBSERVER"
    case listening = "LISTENING"
    case analyzing = "ANALYZING"
    case questionDetected = "QUESTION DETECTED"
    case preparingResponse = "PREPARING RESPONSE"
    case speaking = "SPEAKING"
    case indexing = "INDEXING KNOWLEDGE"
    case idle = "NOT ACTIVE"
}

/// Decides whether an utterance is addressed to MeetMind (not merely mentioning it) and what
/// kind of request it is.
public enum AddressDetector {
    public enum Kind: Equatable, Sendable { case question, invitation, nameOnly }

    public struct Addressing: Equatable, Sendable {
        public let kind: Kind
        public let request: String
    }

    static let invitationVerbs = ["opinion", "think", "explain", "present", "suggest", "compare", "recommend", "summarise",
                                  "summarize", "analyse", "analyze", "propose", "advise", "assess", "evaluate", "walk us through", "your view", "your findings"]

    /// Addressed when the name opens the utterance ("MeetMind, …", "Hey MeetMind …", "OK MeetMind …")
    /// or closes it as a vocative ("…, MeetMind?"). A mention in the middle ("as MeetMind said
    /// yesterday") is not addressing.
    public static func detect(_ text: String, names: [String] = WakeWord.meetMindVariants) -> Addressing? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = WakeWord.nameRange(in: trimmed, names: names) else { return nil }
        let before = trimmed[..<range.lowerBound].lowercased()
            .split(whereSeparator: { !$0.isLetter }).map(String.init)
        let after = String(trimmed[range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: " ,.:;!?-–—'\"").union(.whitespacesAndNewlines))
        let openers: Set<String> = ["hey", "hi", "ok", "okay", "so", "and", "please", "now", "right", "well", "alright", "yes", "hello"]
        let opensWithName = before.allSatisfy { openers.contains($0) } && before.count <= 2
        let closesWithName = after.isEmpty && before.count >= 2
        guard opensWithName || closesWithName else { return nil }
        let request = closesWithName ? String(trimmed[..<range.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: " ,").union(.whitespaces)) : after
        guard !request.isEmpty else { return Addressing(kind: .nameOnly, request: "") }
        let lower = request.lowercased()
        let kind: Kind = invitationVerbs.contains { lower.contains($0) } ? .invitation : .question
        return Addressing(kind: kind, request: request)
    }
}

/// Decides when a speaker has finished their turn, from the words themselves.
public enum TurnDetector {
    static let incompleteEndings: Set<String> = [
        "and", "but", "or", "so", "because", "the", "a", "an", "to", "of", "with", "for", "in", "on", "at", "that",
        "which", "if", "um", "uh", "erm", "like", "about", "my", "our", "your", "their", "is", "are", "was", "what",
        "how", "why", "when", "where", "who", "than", "then", "also", "from", "by", "as",
    ]

    /// True when the text looks cut off mid-sentence.
    public static func isIncomplete(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return true }
        if t.hasSuffix("...") || t.hasSuffix("…") || t.hasSuffix(",") || t.hasSuffix("-") || t.hasSuffix("—") { return true }
        if let last = t.last, ".?!".contains(last) { return false }
        let lastWord = t.split(whereSeparator: { !$0.isLetter && $0 != "'" }).last.map { $0.lowercased() }
        return lastWord.map(incompleteEndings.contains) ?? false
    }
}

/// Recognises utterances that ask MeetMind something (questions and requests).
public enum QuestionDetector {
    static let openers: Set<String> = ["what", "why", "how", "when", "where", "who", "which", "can", "could", "would", "will",
                                       "do", "does", "did", "is", "are", "should", "tell", "show", "give", "explain", "summarise",
                                       "summarize", "compare", "list", "calculate", "find", "check", "analyse", "analyze", "please",
                                       "describe", "help", "remind"]

    public static func isQuestionOrRequest(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasSuffix("?") { return true }
        let words = t.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
        guard let first = words.first, words.count >= 3 else { return false }
        return openers.contains(first) || (first == "and" && words.count > 1 && openers.contains(words[1]))
    }
}

/// Drops microphone transcripts that are really the agent's own voice picked up from the
/// speakers (a safety net behind hardware echo cancellation).
public enum EchoFilter {
    static func words(_ s: String) -> [String] {
        s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    /// Same request heard twice (e.g. once via the microphone and once via computer audio), or one
    /// request contained in another: overlap of meaningful words relative to the shorter one.
    public static func isSameRequest(_ a: String, _ b: String) -> Bool {
        let wa = Set(words(a).filter { $0.count > 2 }), wb = Set(words(b).filter { $0.count > 2 })
        guard !wa.isEmpty, !wb.isEmpty else { return false }
        return Double(wa.intersection(wb).count) / Double(min(wa.count, wb.count)) >= 0.75
    }

    public static func isLikelyEcho(_ heard: String, recentlySpoken: [String]) -> Bool {
        let h = words(heard)
        guard h.count >= 3 else { return false }
        for spoken in recentlySpoken {
            let s = Set(words(spoken))
            let overlap = h.filter(s.contains).count
            if Double(overlap) / Double(h.count) >= 0.7 { return true }
        }
        return false
    }
}

/// Turn-taking state machine: wake word (optional), waiting for a question after the name,
/// follow-up window, and smart end-of-turn holding. Pure logic — fully unit-testable.
public struct ConversationController: Sendable {
    public enum Action: Equatable, Sendable {
        case ask(String, TranscriptSource, RequestPriority)
        /// Answer silently on screen (the question was not addressed to MeetMind).
        case suggest(String, TranscriptSource)
        case waitingForQuestion(TranscriptSource)
        case holdingTurn(TranscriptSource)
        /// Someone explicitly asked the agent to stop talking.
        case stop(TranscriptSource)
    }

    public var settings: ListeningSettings
    public var wakeWaitSeconds: TimeInterval = 10
    /// How long to wait for the rest of an unfinished request ("…we want to talk about").
    public var turnHoldSeconds: TimeInterval = 4
    /// Whether participants' follow-ups (not just the operator's) skip the wake word.
    public var followUpsForParticipants = false

    private var pending: [TranscriptSource: (text: String, deadline: Date)] = [:]
    private var awaitingUntil: [TranscriptSource: Date] = [:]
    private var followUpUntil: [TranscriptSource: Date] = [:]
    private var pendingPriority: [TranscriptSource: RequestPriority] = [:]

    public init(settings: ListeningSettings) { self.settings = settings }

    public var isAwaitingQuestion: Bool { !awaitingUntil.isEmpty }
    public var isHoldingTurn: Bool { !pending.isEmpty }

    public func isFollowUpOpen(for source: TranscriptSource, at now: Date) -> Bool {
        followUpUntil[source].map { now <= $0 } ?? false
    }

    public mutating func agentAnswered(_ source: TranscriptSource, at now: Date) {
        guard settings.followUpContext, settings.followUpWindowSeconds > 0 else { return }
        followUpUntil[source] = now.addingTimeInterval(TimeInterval(settings.followUpWindowSeconds))
    }

    /// - Parameter agentSpeaking: the agent is talking (or about to); an explicit “stop” then stops it.
    public mutating func handle(_ text: String, from source: TranscriptSource, at now: Date, agentSpeaking: Bool = false) -> [Action] {
        guard source == .you || source == .meeting else { return [] }
        let addressing = settings.directQuestionDetection ? AddressDetector.detect(text, names: settings.nameVariants) : nil
        let intent = ConversationalIntentClassifier.classify(addressing?.request ?? text)
        // An explicit request to stop is honoured while the agent talks, or when addressed by name.
        if settings.communication.stopOnRequest, intent == .stopRequest, agentSpeaking || addressing != nil {
            pending[source] = nil
            awaitingUntil = [:]
            followUpUntil = [:]
            return [.stop(source)]
        }
        if let p = pending[source], now <= p.deadline {
            return finalizeOrHold(p.text + " " + text, source, now)
        }
        if let addressing {
            switch addressing.kind {
            case .nameOnly:
                awaitingUntil[source] = now.addingTimeInterval(wakeWaitSeconds)
                return [.waitingForQuestion(source)]
            case .question, .invitation:
                awaitingUntil[source] = nil
                pendingPriority[source] = addressing.kind == .invitation ? .invitation : .directQuestion
                return finalizeOrHold(addressing.request, source, now)
            }
        }
        if let until = awaitingUntil[source], now <= until {
            awaitingUntil[source] = nil
            pendingPriority[source] = .directQuestion
            return finalizeOrHold(text, source, now)
        }
        // Questions to another person ("Sara, what do you think?") and topic changes end any
        // interaction with the agent. When unsure who a question is for, stay silent.
        if intent == .topicChange || AddressingContext.isAddressedToSomeoneElse(text, agentNames: settings.nameVariants) {
            followUpUntil = [:]
            return []
        }
        // Follow-ups inside an active interaction: questions that continue the exchange with the agent.
        if settings.followUpContext, isFollowUpOpen(for: source, at: now), AddressingContext.continuesInteraction(text, intent: intent) {
            pendingPriority[source] = .followUp
            return finalizeOrHold(text, source, now)
        }
        // Participants have taken the floor with their own points: the interaction is over.
        if intent == .statement, text.split(separator: " ").count >= 4 { followUpUntil = [:] }
        // Everything below is opt-in; silent observer never answers ordinary conversation.
        if !settings.silentByDefault {
            if !settings.requireWakeWord, source == .you || QuestionDetector.isQuestionOrRequest(text) {
                pendingPriority[source] = .directQuestion
                return finalizeOrHold(text, source, now)
            }
            if settings.speakAnswersToMyQuestions, source == .you, QuestionDetector.isQuestionOrRequest(text) {
                pendingPriority[source] = .directQuestion
                return finalizeOrHold(text, source, now)
            }
            if settings.textAnswersForUnaddressedQuestions, QuestionDetector.isQuestionOrRequest(text) {
                return [.suggest(text.trimmingCharacters(in: .whitespacesAndNewlines), source)]
            }
        }
        return []
    }

    /// Call periodically: releases held turns whose wait expired and expires stale wake words.
    public mutating func tick(at now: Date) -> [Action] {
        var actions: [Action] = []
        for (source, p) in pending where now > p.deadline {
            pending[source] = nil
            actions.append(.ask(p.text, source, pendingPriority[source] ?? .directQuestion))
        }
        for (source, until) in awaitingUntil where now > until { awaitingUntil[source] = nil }
        return actions
    }

    /// A new utterance started: extend any held turn so the speaker can finish.
    public mutating func speechStarted(_ source: TranscriptSource, at now: Date) {
        if var p = pending[source] {
            p.deadline = now.addingTimeInterval(turnHoldSeconds + 6)
            pending[source] = p
        }
    }

    private mutating func finalizeOrHold(_ text: String, _ source: TranscriptSource, _ now: Date) -> [Action] {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return [] }
        if settings.smartTurnDetection, TurnDetector.isIncomplete(cleaned) {
            pending[source] = (cleaned, now.addingTimeInterval(turnHoldSeconds))
            return [.holdingTurn(source)]
        }
        pending[source] = nil
        return [.ask(cleaned, source, pendingPriority[source] ?? .directQuestion)]
    }
}
