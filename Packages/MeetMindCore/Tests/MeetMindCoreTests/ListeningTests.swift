import AVFoundation
import Foundation
import Testing
@testable import MeetMindCore

private func tone(_ seconds: Double, _ amplitude: Float, freq: Float = 220) -> [Float] {
    (0..<Int(seconds * 16_000)).map { amplitude * sin(2 * .pi * freq * Float($0) / 16_000) }
}

/// Syllable-like speech: 200 ms voiced syllables separated by 80 ms near-silent gaps.
func syllables(_ seconds: Double, _ amplitude: Float) -> [Float] {
    (0..<Int(seconds * 16_000)).map { i in
        let t = Float(i) / 16_000
        let phase = (t / 0.28).truncatingRemainder(dividingBy: 1)
        let envelope: Float = phase < 0.714 ? sin(.pi * phase / 0.714) : 0
        return amplitude * envelope * sin(2 * .pi * 180 * t)
    }
}

private func noise(_ seconds: Double, _ amplitude: Float) -> [Float] {
    (0..<Int(seconds * 16_000)).map { _ in Float.random(in: -amplitude...amplitude) }
}

private func segments(_ audio: [Float], config: AudioSegmenter.Configuration = .init()) -> [AudioSegment] {
    var s = AudioSegmenter(source: .microphone, configuration: config)
    var out: [AudioSegment] = []
    var i = 0
    while i < audio.count {
        let n = min(1_024, audio.count - i)
        for case .segment(let seg) in s.process(Array(audio[i..<(i + n)])) { out.append(seg) }
        i += n
    }
    for case .segment(let seg) in s.flush() { out.append(seg) }
    return out
}

@Suite("Noise handling & VAD")
struct NoiseHandlingTests {
    @Test func steadyFanNoiseIsNotSpeech() {
        // Fan/AC noise well above the static threshold, then a real utterance.
        let audio = noise(4, 0.05) + syllables(1.5, 0.4).map { $0 + Float.random(in: -0.05...0.05) } + noise(1.5, 0.05)
        let found = segments(audio)
        #expect(found.count == 1)
        #expect(abs((found.first?.startTime ?? 0) - 4.0) < 0.5)
    }

    @Test func fastTypingIsIgnored() {
        // Keyboard: 10 ms clicks every 120 ms for 4 s.
        var audio: [Float] = []
        for _ in 0..<33 { audio += noise(0.01, 0.6) + noise(0.11, 0.001) }
        #expect(segments(audio).isEmpty)
    }

    @Test func sensitivityControlsQuietSpeech() {
        let audio = noise(1, 0.002) + tone(1, 0.006) + noise(1.5, 0.002)
        var low = AudioSegmenter.Configuration(); low.sensitivity = 0.5
        var high = AudioSegmenter.Configuration(); high.sensitivity = 2
        #expect(segments(audio, config: low).isEmpty)
        #expect(segments(audio, config: high).count == 1)
    }

    @Test func configurableSilenceEndsTurn() {
        let audio = noise(0.5, 0.001) + tone(0.8, 0.2) + noise(0.6, 0.001) + tone(0.8, 0.2) + noise(2, 0.001)
        var short = AudioSegmenter.Configuration(); short.endSilenceMs = 400
        var long = AudioSegmenter.Configuration(); long.endSilenceMs = 1_200
        #expect(segments(audio, config: short).count == 2) // 600 ms pause ends the turn
        #expect(segments(audio, config: long).count == 1)  // pause is part of the same turn
    }

    @Test func reportsSpeechDurationForBargeIn() {
        var s = AudioSegmenter(source: .microphone)
        _ = s.process(noise(0.5, 0.001) + tone(0.7, 0.2))
        #expect(s.isSpeaking)
        #expect(s.currentSpeechDuration > 0.5)
    }
}

@Suite("Turn detection, echo filter, conversation")
struct ConversationTests {
    @Test func detectsUnfinishedSentences() {
        #expect(TurnDetector.isIncomplete("What was the failure rate for the"))
        #expect(TurnDetector.isIncomplete("Can you compare Android and"))
        #expect(TurnDetector.isIncomplete("So the main issue is,"))
        #expect(TurnDetector.isIncomplete("Let me think..."))
        #expect(!TurnDetector.isIncomplete("What was the failure rate last month?"))
        #expect(!TurnDetector.isIncomplete("Summarise the decisions"))
    }

    @Test func filtersAgentEcho() {
        let spoken = ["The failure rate rose from 1.03% to 2.12% in October, driven by Android card payments."]
        #expect(EchoFilter.isLikelyEcho("the failure rate rose from 1.03 to 2.12 in October", recentlySpoken: spoken))
        #expect(!EchoFilter.isLikelyEcho("Can you show me the error codes for iOS?", recentlySpoken: spoken))
        #expect(!EchoFilter.isLikelyEcho("Okay", recentlySpoken: spoken))
    }

    @Test func silentObserverIgnoresOrdinaryConversation() {
        var c = ConversationController(settings: ListeningSettings())
        let t = Date()
        for line in ["What is the plan for Q4?", "Hi, how are you?", "Sara, can you check the error codes?",
                     "I think we should wait until Friday.", "As MeetMind said earlier, the rate went up.", "Can you share your screen?"] {
            #expect(c.handle(line, from: .meeting, at: t).isEmpty, "\(line)")
            #expect(c.handle(line, from: .you, at: t).isEmpty, "\(line)")
        }
    }

    @Test func directAddressingIsDetected() {
        var c = ConversationController(settings: ListeningSettings())
        let t = Date()
        #expect(c.handle("MeetMind, what is the root cause?", from: .meeting, at: t) == [.ask("what is the root cause", .meeting, .directQuestion)])
        #expect(c.handle("Hey MeetMind, give us your opinion.", from: .you, at: t) == [.ask("give us your opinion", .you, .invitation)])
        #expect(c.handle("What do you think about this dashboard, MeetMind?", from: .meeting, at: t + 30)
                == [.ask("What do you think about this dashboard", .meeting, .invitation)])
    }

    @Test func nameThenQuestion() {
        var c = ConversationController(settings: ListeningSettings())
        let t = Date()
        #expect(c.handle("MeetMind?", from: .meeting, at: t) == [.waitingForQuestion(.meeting)])
        #expect(c.isAwaitingQuestion)
        #expect(c.handle("Which channel is worst?", from: .meeting, at: t + 3) == [.ask("Which channel is worst?", .meeting, .directQuestion)])
        #expect(c.handle("MeetMind.", from: .meeting, at: t + 20) == [.waitingForQuestion(.meeting)])
        _ = c.tick(at: t + 40)
        #expect(!c.isAwaitingQuestion)
    }

    @Test func followUpsInsideAnActiveInteractionOnly() {
        var c = ConversationController(settings: ListeningSettings())
        let t = Date()
        _ = c.handle("MeetMind, what drove the increase?", from: .you, at: t)
        c.agentAnswered(.you, at: t + 2)
        #expect(c.handle("And what about iOS?", from: .you, at: t + 8) == [.ask("And what about iOS?", .you, .followUp)])
        #expect(c.handle("OK, thanks.", from: .you, at: t + 9).isEmpty)                    // not a question
        #expect(c.handle("What about Android?", from: .meeting, at: t + 9).isEmpty)        // another speaker
        #expect(c.handle("Can you check that again?", from: .you, at: t + 40).isEmpty)     // window closed
        var off = ListeningSettings(); off.followUpContext = false
        var c2 = ConversationController(settings: off)
        _ = c2.handle("MeetMind, what drove the increase?", from: .you, at: t)
        c2.agentAnswered(.you, at: t + 2)
        #expect(c2.handle("And what about iOS?", from: .you, at: t + 8).isEmpty)
    }

    @Test func optInModesStillWorkWhenSilentModeIsOff() {
        var s = ListeningSettings(); s.silentByDefault = false; s.requireWakeWord = false
        var c = ConversationController(settings: s)
        let t = Date()
        #expect(c.handle("How many failures were there yesterday?", from: .you, at: t) == [.ask("How many failures were there yesterday?", .you, .directQuestion)])
        #expect(c.handle("I think we should wait.", from: .meeting, at: t).isEmpty)
    }

    @Test func smartTurnWaitsForTheRestOfTheSentence() {
        var c = ConversationController(settings: ListeningSettings())
        let t = Date()
        #expect(c.handle("MeetMind, compare the failure rate of Android and", from: .you, at: t) == [.holdingTurn(.you)])
        #expect(c.handle("iOS for October.", from: .you, at: t + 1) == [.ask("compare the failure rate of Android and iOS for October.", .you, .invitation)])
        #expect(c.handle("MeetMind, what about the", from: .you, at: t + 10) == [.holdingTurn(.you)])
        #expect(c.tick(at: t + 12).isEmpty)                                         // still waiting (4 s)
        #expect(c.tick(at: t + 14.5) == [.ask("what about the", .you, .directQuestion)])
    }

    @Test func speakingPolicyDefaultsPrioritiseSilence() {
        let s = ListeningSettings()
        #expect(s.silentByDefault && s.requireWakeWord && s.directQuestionDetection && s.followUpContext && s.completeWhenInterrupted)
        #expect(!s.textAnswersForUnaddressedQuestions && !s.speakAnswersToMyQuestions && !s.bargeIn)
        var textOnly = s; textOnly.textOnlyResponses = true
        #expect(s.mayVoiceAnswers && !textOnly.mayVoiceAnswers)
        #expect(RequestPriority.userRequest < .directQuestion && .directQuestion < .invitation && .invitation < .followUp)
    }


    @Test func listeningSettingsPersistWithDefaults() throws {
        let s = try SettingsCoding.decode(Data(#"{"listening":{"requireWakeWord":false}}"#.utf8), defaults: AppSettings())
        #expect(s.listening.requireWakeWord == false)
        #expect(s.listening.echoCancellation)
        #expect(s.listening.endOfTurnSilenceMs == 800)
    }
}

@Suite("Audio devices & echo-cancelled playback")
struct AudioDeviceTests {
    @Test func listsInputDevicesWithStableIDs() {
        let devices = AudioDevices.inputDevices()
        print("INPUT DEVICES \(devices.map { "\($0.name) [\($0.transport)]\($0.isDefault ? " default" : "")" })")
        #expect(!devices.isEmpty)
        #expect(devices.filter(\.isDefault).count <= 1)
        for d in devices { #expect(AudioDevices.deviceID(forUID: d.id) != nil) }
        print("MIC MODE \(AudioDevices.activeMicrophoneMode.rawValue)")
    }

    @Test func detectsAudioContainer() {
        #expect(EngineClipPlayer.fileExtension(for: WAVEncoder.encode([0, 0.1])) == "wav")
        #expect(EngineClipPlayer.fileExtension(for: Data("OggS....".utf8)) == "ogg")
        #expect(EngineClipPlayer.fileExtension(for: Data([0xFF, 0xFB, 0x90, 0x00])) == "mp3")
    }

    @MainActor
    @Test(.enabled(if: integrationEnabled)) func playsSpeechThroughVoiceProcessingEngine() async throws {
        // Same setup as a live session: voice processing (echo cancellation) on the capture engine.
        let mic = MicrophoneCapture()
        let stream = try mic.start(echoCancellation: true)
        let drain = Task { for await _ in stream {} }
        let player = EngineClipPlayer(engine: mic.engine)
        let tone = (0..<16_000).map { Float(0.2) * sin(2 * .pi * 440 * Float($0) / 16_000) } // 1 s
        let start = ContinuousClock.now
        try await player.play(WAVEncoder.encode(tone), volume: 0.05)
        let elapsed = start.duration(to: .now)
        print("VP ENGINE PLAYBACK \(elapsed) running=\(mic.engine.isRunning)")
        #expect(elapsed >= .milliseconds(900))
        player.detach()
        mic.stop()
        drain.cancel()
    }

    @MainActor
    @Test(.enabled(if: integrationEnabled)) func playsSpeechThroughCaptureEngine() async throws {
        let engine = AVAudioEngine()
        let player = EngineClipPlayer(engine: engine)
        let wav = WAVEncoder.encode(Array(repeating: Float(0), count: 8_000)) // 0.5 s of silence
        let start = ContinuousClock.now
        try await player.play(wav, volume: 0)
        let elapsed = start.duration(to: .now)
        print("ENGINE PLAYBACK \(elapsed)")
        #expect(elapsed >= .milliseconds(400))
        player.detach()
        engine.stop()
    }
}

@Suite("Microphone channel handling & questions")
struct MicChannelTests {
    @Test func voiceProcessingChannelIsNotDiluted() throws {
        // 9-channel 48 kHz buffer like macOS voice processing: voice on channel 0, others silent.
        let layout = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 9))
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channelLayout: layout)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
        buffer.frameLength = 4_800
        for i in 0..<4_800 {
            buffer.floatChannelData![0][i] = 0.2 * sin(2 * .pi * 300 * Float(i) / 48_000)
            for c in 1..<9 { buffer.floatChannelData![c][i] = 0 }
        }
        let out = AudioResampler().convert(buffer)
        let rms = (out.reduce(0) { $0 + $1 * $1 } / Float(max(out.count, 1))).squareRoot()
        #expect(out.count > 1_200) // resampler keeps ~15 ms back on the first buffer
        #expect(rms > 0.12) // ≈ 0.141 for a 0.2 sine; averaging 9 channels would give ≈ 0.016
    }

    @Test func recognisesQuestionsAndRequests() {
        #expect(QuestionDetector.isQuestionOrRequest("How are you doing?"))
        #expect(QuestionDetector.isQuestionOrRequest("Can you summarise the decisions so far"))
        #expect(QuestionDetector.isQuestionOrRequest("Explain the increase in failures"))
        #expect(!QuestionDetector.isQuestionOrRequest("I think we should wait until Friday."))
        #expect(!QuestionDetector.isQuestionOrRequest("Hello."))
    }

    @Test func addressDetectorDistinguishesMentionsFromAddressing() {
        #expect(AddressDetector.detect("I agree with what MeetMind found yesterday") == nil)
        #expect(AddressDetector.detect("MeetMind, explain the dashboard")?.kind == .invitation)
        #expect(AddressDetector.detect("Okay MeetMind, what happened in the previous meeting?")?.kind == .question)
        #expect(AddressDetector.detect("MeetMind")?.kind == .nameOnly)
        #expect(AddressDetector.detect("can you summarise the discussion, MeetMind?")?.request == "can you summarise the discussion")
    }
}

@Suite("Guest participant voice output", .enabled(if: integrationEnabled))
struct GuestOutputTests {
    @MainActor
    @Test func playsOnASelectedOutputDevice() async throws {
        let outputs = AudioDevices.outputDevices()
        print("OUTPUT DEVICES \(outputs.map(\.name)) cable=\(AudioDevices.virtualCable()?.name ?? "none")")
        let device = try #require(AudioDevices.virtualCable() ?? outputs.first)
        let player = try DeviceClipPlayer(outputDeviceUID: device.id)
        let tone = (0..<8_000).map { Float(0.1) * sin(2 * .pi * 440 * Float($0) / 16_000) } // 0.5 s
        let start = ContinuousClock.now
        try await player.play(WAVEncoder.encode(tone), volume: 0)
        print("DEVICE PLAYBACK on \(player.deviceName): \(start.duration(to: .now))")
        #expect(start.duration(to: .now) >= .milliseconds(400))
        player.shutdown()
    }
}

@Suite("Playback watchdog", .enabled(if: integrationEnabled))
struct PlaybackWatchdogTests {
    @MainActor
    @Test func deviceStoppingMidSentenceDoesNotBlockSpeech() async throws {
        let device = try #require(AudioDevices.virtualCable() ?? AudioDevices.outputDevices().first)
        let player = try DeviceClipPlayer(outputDeviceUID: device.id)
        let tone = (0..<32_000).map { Float(0.1) * sin(2 * .pi * 440 * Float($0) / 16_000) } // 2 s
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            player.engine.stop() // simulate the device disappearing mid-sentence
        }
        let start = ContinuousClock.now
        try await player.play(WAVEncoder.encode(tone), volume: 0)
        let elapsed = start.duration(to: .now)
        print("RECOVERED AFTER \(elapsed)")
        #expect(elapsed < .seconds(6)) // 2 s clip + 3 s watchdog margin
        // The next sentence still plays.
        try await player.play(WAVEncoder.encode(Array(tone.prefix(4_000))), volume: 0)
        player.shutdown()
    }
}

@Suite("Watchdog does not cut the next sentence", .enabled(if: integrationEnabled))
struct WatchdogIsolationTests {
    @MainActor
    @Test func secondSentencePlaysInFull() async throws {
        let device = try #require(AudioDevices.virtualCable() ?? AudioDevices.outputDevices().first)
        let player = try DeviceClipPlayer(outputDeviceUID: device.id)
        let short = WAVEncoder.encode(Array(repeating: Float(0), count: 16_000))      // 1 s → watchdog at 4 s
        let long = WAVEncoder.encode(Array(repeating: Float(0), count: 16_000 * 6))   // 6 s
        try await player.play(short, volume: 0)
        let start = ContinuousClock.now
        try await player.play(long, volume: 0)
        print("SECOND SENTENCE \(start.duration(to: .now))")
        #expect(start.duration(to: .now) >= .seconds(5.5)) // not cut at ~3 s by the first clip's watchdog
        player.shutdown()
    }
}

@Suite("Custom agent name")
struct AgentNameTests {
    @Test func respondsToTheConfiguredName() {
        var s = ListeningSettings(); s.agentName = "Nora"; s.alternateNames = ["Norah"]
        var c = ConversationController(settings: s)
        let t = Date()
        #expect(c.handle("Nora, what is the root cause?", from: .meeting, at: t) == [.ask("what is the root cause", .meeting, .directQuestion)])
        #expect(c.handle("What do you recommend, Norah?", from: .meeting, at: t + 60) == [.ask("What do you recommend", .meeting, .invitation)])
        #expect(c.handle("MeetMind, what is the root cause?", from: .meeting, at: t + 120).isEmpty) // old name no longer used
        #expect(c.handle("I spoke with Nora yesterday about the release.", from: .meeting, at: t + 180).isEmpty) // a mention, not addressing
    }

    @Test func nameVariantsIncludeSplitCamelCase() {
        #expect(WakeWord.variants(for: "DataBuddy").contains("data buddy"))
        #expect(WakeWord.variants(for: "MeetMind").contains("meat mind"))
        #expect(WakeWord.variants(for: "  ").contains("meetmind"))
    }
}


@Suite("Duplicate requests")
struct DuplicateRequestTests {
    @Test func sameQuestionFromTwoSourcesIsOneRequest() {
        #expect(EchoFilter.isSameRequest("Can you tell us details about Dukan Bank?", "Hey Bob, we want to talk about the Dukan Bank. Can you tell us details about Dukan Bank?"))
        #expect(EchoFilter.isSameRequest("what is the root cause", "What is the root cause?"))
        #expect(!EchoFilter.isSameRequest("What is the root cause?", "What should we do next week?"))
    }

    @Test func pauseInsideARequestIsWaitedFor() {
        var s = ListeningSettings(); s.agentName = "Bob"
        var c = ConversationController(settings: s)
        let t = Date()
        #expect(c.handle("Hey, Bob, we want to talk about", from: .you, at: t) == [.holdingTurn(.you)])
        c.speechStarted(.you, at: t + 3)               // starts speaking again within the hold
        #expect(c.tick(at: t + 6).isEmpty)
        #expect(c.handle("the Dukan bank. Can you tell us details about it?", from: .you, at: t + 7)
                == [.ask("we want to talk about the Dukan bank. Can you tell us details about it?", .you, .directQuestion)])
    }
}
