import Foundation
import Testing
@testable import MeetMindCore

@Suite("Human-like communication")
struct CommunicationTests {
    private func controller() -> ConversationController {
        var s = ListeningSettings()
        s.agentName = "MeetMind"
        return ConversationController(settings: s)
    }

    private func asked(_ actions: [ConversationController.Action]) -> String? {
        for case .ask(let q, _, _) in actions { return q }
        return nil
    }

    // MARK: Intent (general patterns, not fixed sentences)

    @Test func classifiesConversationalIntent() {
        let cases: [(String, ConversationalIntent)] = [
            ("Can you hear me?", .audioCheck), ("Can everyone hear me OK?", .audioCheck), ("Am I coming through?", .audioCheck),
            ("Is my audio clear?", .audioCheck), ("Are you with us?", .presenceCheck), ("Are you still there?", .presenceCheck),
            ("Does that make sense?", .understandingCheck), ("Do you agree?", .agreementRequest),
            ("What do you think?", .opinionRequest), ("What's your recommendation?", .opinionRequest),
            ("Can you elaborate?", .elaborationRequest), ("Why do you think that?", .elaborationRequest),
            ("Didn't we discuss this last week?", .historyRequest), ("Could you summarise what we have discussed?", .summaryRequest),
            ("Stop, please.", .stopRequest), ("Okay, that's enough, thanks.", .stopRequest), ("Let's move on.", .topicChange),
            ("Any questions?", .openInvitation), ("Thanks!", .thanks), ("Good morning everyone", .greeting),
            ("Why is the project delayed?", .question), ("We have had failures since the latest release.", .statement),
        ]
        for (text, expected) in cases {
            #expect(ConversationalIntentClassifier.classify(text) == expected, "\(text)")
        }
        // "Stop" inside a business sentence is not a request to stop talking.
        #expect(ConversationalIntentClassifier.classify("We need to stop the release until the fix is tested.") == .statement)
    }

    // MARK: Test 1 & 2 — "Can you hear me?" from the audio actually received

    @Test func audioCheckReflectsTheRealAudio() {
        let clear = SocialResponder.reply(to: .audioCheck, hearing: .clear)
        #expect(clear == "Yes, loud and clear.")
        #expect(SocialResponder.reply(to: .audioCheck, hearing: .unclear)?.contains("breaking up") == true)
        #expect(SocialResponder.reply(to: .audioCheck, hearing: .notReceiving) == "Sorry, I can't hear you at the moment. Could you try again?")
        for hearing in [HearingQuality.clear, .unclear, .notReceiving] {
            let r = SocialResponder.reply(to: .audioCheck, hearing: hearing)!.lowercased()
            #expect(!r.contains("microphone") && !r.contains("scope") && !r.contains("access") && !r.contains("settings"))
        }
    }

    @Test func hearingQualityComesFromTheAudio() {
        var a = AudioAwareness()
        let now = Date()
        a.record(.meeting, text: "Can you hear me?", noSpeechProbability: 0.05, durationSeconds: 1.2, at: now)
        #expect(a.quality(for: .meeting, at: now) == .clear)
        a.record(.meeting, text: "hear", noSpeechProbability: 0.7, durationSeconds: 3, at: now)
        #expect(a.quality(for: .meeting, at: now) == .unclear)
        #expect(AudioAwareness.assess(text: "can you", noSpeechProbability: 0.1, durationSeconds: 6) == .unclear)   // breaking up
        #expect(a.quality(for: .you, at: now) == .notReceiving)                                                       // nothing received
        #expect(a.quality(for: .meeting, at: now.addingTimeInterval(120)) == .notReceiving)                           // stale
    }

    @Test func addressedAudioCheckIsAnswered() {
        var c = controller()
        #expect(asked(c.handle("MeetMind, can you hear me?", from: .meeting, at: Date())) == "can you hear me")
    }

    // MARK: Test 3 — questions between participants

    @Test func questionsBetweenParticipantsStaySilent() {
        var c = controller()
        let now = Date()
        #expect(c.handle("What do you think about this solution?", from: .meeting, at: now).isEmpty)
        #expect(c.handle("I think it is a good approach.", from: .meeting, at: now.addingTimeInterval(3)).isEmpty)
        // Addressed to another person by name, even right after the agent answered.
        c.agentAnswered(.meeting, at: now)
        #expect(c.handle("Sara, what do you think?", from: .meeting, at: now.addingTimeInterval(2)).isEmpty)
        #expect(c.handle("What do you think, Sara?", from: .meeting, at: now.addingTimeInterval(3)).isEmpty)
    }

    // MARK: Test 4 & 5 — direct invitation and follow-up

    @Test func directInvitationThenFollowUp() {
        var c = controller()
        let now = Date()
        #expect(asked(c.handle("MeetMind, what do you think?", from: .meeting, at: now)) == "what do you think")
        c.agentAnswered(.meeting, at: now.addingTimeInterval(5))
        #expect(asked(c.handle("Why do you think that?", from: .meeting, at: now.addingTimeInterval(8))) == "Why do you think that?")
        c.agentAnswered(.meeting, at: now.addingTimeInterval(12))
        #expect(asked(c.handle("Can you explain that further?", from: .meeting, at: now.addingTimeInterval(14))) != nil)
    }

    @Test func interactionEndsWhenParticipantsMoveOn() {
        var c = controller()
        let now = Date()
        c.agentAnswered(.meeting, at: now)
        // Someone else takes the floor with their own point: later questions are theirs, not the agent's.
        #expect(c.handle("I think we should check with the vendor first before we decide anything.", from: .meeting, at: now.addingTimeInterval(2)).isEmpty)
        #expect(c.handle("What do you think?", from: .meeting, at: now.addingTimeInterval(4)).isEmpty)
        // A topic change also closes it.
        c.agentAnswered(.you, at: now)
        #expect(c.handle("Let's move on.", from: .you, at: now.addingTimeInterval(1)).isEmpty)
        #expect(c.handle("What about the budget?", from: .you, at: now.addingTimeInterval(2)).isEmpty)
    }

    // MARK: Test 10 — explicit stop

    @Test func explicitStopStopsTheAgent() {
        var c = controller()
        #expect(c.handle("Stop, please.", from: .meeting, at: Date(), agentSpeaking: true) == [.stop(.meeting)])
        #expect(c.handle("MeetMind, stop.", from: .you, at: Date()) == [.stop(.you)])
        // Not speaking and not addressed: an ordinary "stop" in the conversation is ignored.
        #expect(c.handle("Stop.", from: .meeting, at: Date(), agentSpeaking: false).isEmpty)
    }

    // MARK: Tests 6, 7, 9 — natural wording (communication layer)

    @Test func polishRemovesProcessNarrationAndTimestamps() {
        #expect(NaturalResponseGenerator.polish("At 12:43, the failure rate is 15%, which is higher than expected.")
                == "The failure rate is 15%, which is higher than expected.")
        #expect(NaturalResponseGenerator.polish("Based on my analysis of the transcript, the integration is the main risk.")
                == "The integration is the main risk.")
        #expect(NaturalResponseGenerator.polish("I have detected text on the shared screen. Failures doubled in October.")
                == "Failures doubled in October.")
        #expect(NaturalResponseGenerator.polish("As an AI language model, I recommend resolving the dependencies first.")
                == "I recommend resolving the dependencies first.")
        #expect(NaturalResponseGenerator.polish("Certainly! The main reason is the late testing.") == "The main reason is the late testing.")
        // Uncertainty and qualifications are kept.
        let hedged = "The failure rate rose from 8% to 15%. The root cause isn't confirmed yet, but I'd check the recent integration changes."
        #expect(NaturalResponseGenerator.polish(hedged) == hedged)
    }

    @Test func communicationRulesCoverTheBehaviour() {
        for spoken in [true, false] {
            let rules = NaturalResponseGenerator.communicationRules(CommunicationSettings(), spoken: spoken)
            for phrase in ["timestamps", "camera", "hypothesis as", "Disagree respectfully", "As an AI", "my analysis"] {
                #expect(rules.contains(phrase), "\(spoken ? "spoken" : "written") rules miss “\(phrase)”")
            }
        }
        #expect(NaturalResponseGenerator.communicationRules(CommunicationSettings(), spoken: true).count < 1_000)
        #expect(NaturalResponseGenerator.guidance(for: .elaborationRequest)?.contains("previous answer") == true)
    }

    // MARK: Test 8 — no camera/microphone monitoring on screen

    @Test func screenAnalysisIgnoresCallIndicators() {
        #expect(ScreenAnalyzer.prompt.contains("Never report anyone's camera or microphone status"))
    }

    // MARK: Speech delivery

    @Test func speechTextIsSpeakable() {
        let s = SpeechText.prepare("The rate is 15% [S1] (see /Users/me/report.xlsx), e.g. Android & iOS [12:43].")
        #expect(!s.contains("[S1]") && !s.contains("/Users") && !s.contains("12:43") && !s.contains("&"))
        #expect(s.contains("for example"))
        #expect(SpeechText.prepare("Due on 25/11/2026.").contains("25/11/2026"))
    }

    @Test func sentencesAreReleasedAsSoonAsTheyAreComplete() {
        var streamer = SentenceStreamer()
        #expect(streamer.feed("The failure rate has incr").isEmpty)
        #expect(streamer.feed("The failure rate has increased to 15%. The ro") == ["The failure rate has increased to 15%."])
        #expect(streamer.feed("The failure rate has increased to 15%. The root cause, e.g. the release, isn't confirmed yet. I'd").isEmpty == false)
        #expect(streamer.finish("The failure rate has increased to 15%. The root cause, e.g. the release, isn't confirmed yet. I'd check it.") == "I'd check it.")
    }
}

@Suite("Human-like communication with the local model", .enabled(if: integrationEnabled), .serialized)
@MainActor
struct CommunicationIntegrationTests {
    @Test func naturalFastSpokenAnswers() async throws {
        let storage = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: storage) }
        let db = try await makeMigratedDatabase()
        let meetings = MeetingRepository(database: db)
        let knowledge = MeetingKnowledgeStore(database: db, vectors: VectorStore(database: db), ollama: OllamaClient(), embeddingModel: "qwen3-embedding:0.6b")
        let services = IntelligenceServices(ollama: OllamaClient(), reasoningModel: "qwen3.5:9b", visionModel: "qwen3.5:9b", knowledge: knowledge,
                                            meetings: meetings, documents: { _ in [] }, latestAnalysis: { nil }, rerunAnalysis: nil,
                                            screenshotsDirectory: nil, screenshotRetentionDays: 0)
        let intel = MeetingIntelligence(servicesProvider: { services })
        intel.agentName = "Nora"
        let m = try await meetings.create(title: "Payments review", mode: .analyst, audioSource: "test", consent: true)
        intel.meetingStarted(m)
        await intel.drain()
        let lines: [(TranscriptSource, String)] = [
            (.meeting, "Since the latest release we have more transaction failures in the payment integration."),
            (.you, "Last period the failure rate was eight percent, now it's fifteen percent."),
            (.meeting, "Most of the failures are integration response errors between the core system and the card gateway."),
            (.meeting, "We haven't confirmed the root cause yet."),
        ]
        let entries = lines.enumerated().map { TranscriptEntry(meetingID: m.id, source: $0.element.0, offset: Double($0.offset * 15), duration: 6, text: $0.element.1) }

        let banned = ["based on my analysis", "as an ai", "transcript", "ocr", "screen capture", "certainly", "absolutely", "according to the available data"]
        func check(_ text: String) {
            let lower = text.lowercased()
            for phrase in banned { #expect(!lower.contains(phrase), "contains “\(phrase)”: \(text)") }
            #expect(text.range(of: #"\b\d{1,2}:\d{2}\b"#, options: .regularExpression) == nil, "timestamp: \(text)")
        }

        // Warm the model like the app does at activation.
        _ = try? await OllamaClient().chat(ChatRequest(model: "qwen3.5:9b", messages: [ChatMessage(role: .system, content: intel.systemPrompt(spoken: true, history: false)),
                                                                                       ChatMessage(role: .user, content: "Ready?")], think: false,
                                                        options: GenerationOptions(numCtx: GenerationOptions.sharedContext, numPredict: 1), keepAlive: "30m"))
        for question in ["what do you think?", "Why do you think that?", "Is the release definitely the root cause?", "Can you explain the main issue?"] {
            let start = ContinuousClock.now
            var firstSentenceAt: Duration?
            var sentences: [String] = []
            let answer = try await intel.ask(question, transcript: entries, spoken: true, askedBy: .meeting) { sentence in
                if firstSentenceAt == nil { firstSentenceAt = start.duration(to: .now) }
                sentences.append(sentence)
            }
            print("Q: \(question)\nFIRST SENTENCE after \(firstSentenceAt.map { "\($0)" } ?? "-") · total \(start.duration(to: .now))\nA: \(answer.text)\n")
            #expect(answer.spokenDuringGeneration)
            #expect(!sentences.isEmpty)
            #expect(firstSentenceAt.map { $0 < .seconds(4) } == true)
            check(answer.text)
            if question.contains("definitely") {
                #expect(answer.text.lowercased().range(of: #"not (yet )?(been )?confirmed|isn't confirmed|not certain|can't say|need to|would need|verify|validate|likely|possible|could"#,
                                                       options: .regularExpression) != nil)
            }
        }
    }
}

@Suite("Shared screen in the Teams window")
struct TeamsScreenReadingTests {
    @Test func sparseSlideInsideTeamsIsAnalysedGalleryIsNot() {
        let slideInTeams = """
        Chat People Raise React View More Camera Mic Share Leave
        Project timeline
        Phase 1: Discovery — 3 weeks
        Phase 2: Build — 8 weeks
        Go-live: March
        """
        #expect(ScreenContentClassifier.classify(slideInTeams) != .videoCall)
        #expect(ScreenContentClassifier.classify(slideInTeams).worthAnalysing)
        let gallery = "Sara Ahmed  Omar K  Chat People Raise React View More Camera Mic Share Leave"
        #expect(ScreenContentClassifier.classify(gallery) == .videoCall)
        #expect(ScreenContentClassifier.classify("Revenue chart").worthAnalysing)       // charts with little text are read by vision
    }

    @Test func recognisesQuestionsAboutTheScreen() {
        for q in ["Can you estimate the duration from the slide?", "What does this dashboard show?", "Look at the chart, is it growing?",
                  "Can you see my screen?", "What are the figures in the table?"] {
            #expect(MeetingIntelligence.isScreenQuestion(q), "\(q)")
        }
        #expect(!MeetingIntelligence.isScreenQuestion("What do you think about the vendor?"))
    }
}

@Suite("On-demand screen reading with the local model", .enabled(if: integrationEnabled), .serialized)
@MainActor
struct OnDemandScreenIntegrationTests {
    @Test func readsTheSlideWhenAsked() async throws {
        let db = try await makeMigratedDatabase()
        let meetings = MeetingRepository(database: db)
        let knowledge = MeetingKnowledgeStore(database: db, vectors: VectorStore(database: db), ollama: OllamaClient(), embeddingModel: "qwen3-embedding:0.6b")
        let services = IntelligenceServices(ollama: OllamaClient(), reasoningModel: "qwen3.5:9b", visionModel: "qwen3.5:9b", knowledge: knowledge,
                                            meetings: meetings, documents: { _ in [] }, latestAnalysis: { nil }, rerunAnalysis: nil,
                                            screenshotsDirectory: nil, screenshotRetentionDays: 0)
        let intel = MeetingIntelligence(servicesProvider: { services })
        let m = try await meetings.create(title: "Project review", mode: .analyst, audioSource: "test", consent: true)
        intel.meetingStarted(m)
        await intel.drain()
        let slide = slideImage("Project timeline", ["Phase 1: Discovery - 3 weeks", "Phase 2: Build - 8 weeks", "Phase 3: Testing - 4 weeks", "Go-live: March 2027"])
        let ocr = "Chat People Raise React View More Camera Mic Share Leave\n" + ScreenSources.ocr(slide)
        intel.screenProvider = { (slide, ocr) }
        // Nothing analysed before: the agent must look at the screen when asked.
        #expect(intel.screens.isEmpty)
        let answer = try await intel.ask("Can you estimate the total duration from the slide?", transcript: [], spoken: true, askedBy: .meeting)
        print("ON-DEMAND: \(answer.text) error=\(intel.lastError ?? "-") category=\(String(describing: intel.currentScreenCategory))")
        #expect(intel.screens.count == 1)
        #expect(answer.text.contains("15") || answer.text.lowercased().contains("fifteen"))
        #expect(!answer.text.lowercased().contains("cannot see") && !answer.text.lowercased().contains("can't see"))
    }
}

@Suite("Back-to-back meetings")
@MainActor
struct BackToBackMeetingTests {
    @Test func endingThePreviousMeetingDoesNotClearTheNewOne() async throws {
        let db = try await makeMigratedDatabase()
        let meetings = MeetingRepository(database: db)
        let knowledge = MeetingKnowledgeStore(database: db, vectors: VectorStore(database: db), ollama: OllamaClient(), embeddingModel: nil)
        let services = IntelligenceServices(ollama: OllamaClient(), reasoningModel: "none", visionModel: "none", knowledge: knowledge,
                                            meetings: meetings, documents: { _ in [] }, latestAnalysis: { nil }, rerunAnalysis: nil,
                                            screenshotsDirectory: nil, screenshotRetentionDays: 0)
        let intel = MeetingIntelligence(servicesProvider: { services })
        let a = try await meetings.create(title: "Short call", mode: .analyst, audioSource: "test", consent: true)
        let b = try await meetings.create(title: "Slides review", mode: .analyst, audioSource: "test", consent: true)
        intel.meetingStarted(a)
        intel.meetingEnded(a, entries: [])
        intel.meetingStarted(b)          // starts while A is still being wrapped up
        await intel.drain()
        #expect(intel.meeting?.id == b.id)
    }
}

@Suite("Choosing the right Teams window")
struct TeamsWindowChoiceTests {
    @Test func lobbyPageLosesToTheWindowShowingTheSlide() {
        let lobby = """
        Microsoft Teams  jj  Your camera is turned off  Your mic is muted
        When the meeting starts, we'll let people know you're waiting. Someone in the meeting should let you in soon.
        Computer audio  Phone audio  Don't use audio  Join now
        """
        let slide = """
        Chat People Raise React View More Camera Mic Share Leave  Sara is presenting
        Project timeline  Phase 1: Discovery 3 weeks  Phase 2: Build 8 weeks  Phase 3: Testing 4 weeks  Go-live: March 2027
        """
        #expect(ScreenSources.isLobbyPage(lobby))
        #expect(!ScreenSources.isLobbyPage(slide))
        #expect(ScreenSources.contentScore(slide) > ScreenSources.contentScore(lobby))
        #expect(ScreenContentClassifier.classify(lobby) == .videoCall)      // never analysed (and no camera/mic talk)
        #expect(ScreenContentClassifier.classify(slide).worthAnalysing)
    }
}
