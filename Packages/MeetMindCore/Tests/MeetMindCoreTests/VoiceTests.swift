import Foundation
import Synchronization
import Testing
@testable import MeetMindCore

private func ttsService(_ handler: @escaping StubURLProtocol.Handler) -> (GoogleCloudTTSService, String) {
    let (session, host) = StubURLProtocol.session(handler)
    return (GoogleCloudTTSService(apiKey: "AIzaTEST-KEY-0000000000000000000000", baseURL: URL(string: "https://\(host)/v1/")!,
                                  session: session), host)
}

private let studioQ = VoiceSelection(languageCode: "en-US", name: "en-US-Studio-Q")

@Suite("Google Cloud TTS (wire format)")
struct GoogleTTSTests {
    @Test func defaultVoiceIsStudioQ() {
        #expect(AppSettings().voice.voiceName == "en-US-Studio-Q")
        #expect(AppSettings().voice.languageCode == "en-US")
        #expect(GoogleCloudTTSService.supportedLanguages.map(\.code) == ["en-US", "en-GB"])
    }

    @Test func listVoicesFiltersGeminiAndSortsByQuality() async throws {
        let (service, host) = ttsService { _ in
            (200, Data(#"""
            {"voices":[
              {"name":"en-US-Standard-A","languageCodes":["en-US"],"ssmlGender":"MALE","naturalSampleRateHertz":24000},
              {"name":"Achernar","languageCodes":["en-US"],"ssmlGender":"FEMALE","naturalSampleRateHertz":24000},
              {"name":"en-US-Chirp3-HD-Charon","languageCodes":["en-US"],"ssmlGender":"MALE","naturalSampleRateHertz":24000},
              {"name":"en-US-Studio-Q","languageCodes":["en-US"],"ssmlGender":"MALE","naturalSampleRateHertz":24000}
            ]}
            """#.utf8))
        }
        let voices = try await service.listVoices(languageCode: "en-US")
        #expect(voices.map(\.name) == ["en-US-Studio-Q", "en-US-Chirp3-HD-Charon", "en-US-Standard-A"])
        #expect(voices[1].family == "Chirp3 HD")
        #expect(voices[0].displayName == "Studio Q · Male")
        #expect(!voices[1].supportsPitch && voices[0].supportsPitch)

        let request = try #require(StubURLProtocol.recorded(host).first)
        #expect(request.value(forHTTPHeaderField: "X-Goog-Api-Key") == "AIzaTEST-KEY-0000000000000000000000")
        #expect(request.url?.absoluteString.contains("AIza") == false) // key never in the URL
        #expect(request.url?.query == "languageCode=en-US")
    }

    @Test func synthesizeSendsCorrectBodyAndDecodesAudio() async throws {
        let audio = Data("fake-mp3-bytes".utf8)
        let (service, host) = ttsService { _ in (200, Data(#"{"audioContent":"\#(audio.base64EncodedString())"}"#.utf8)) }
        var voice = studioQ
        voice.speakingRate = 1.1
        voice.pitch = -2
        let result = try await service.synthesize("Hello team.", voice: voice)
        #expect(result.data == audio)
        #expect(result.encoding == .mp3)

        let body = try #require(StubURLProtocol.recorded(host).first?.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect((json["input"] as? [String: Any])?["text"] as? String == "Hello team.")
        #expect((json["voice"] as? [String: Any])?["name"] as? String == "en-US-Studio-Q")
        let config = try #require(json["audioConfig"] as? [String: Any])
        #expect(config["audioEncoding"] as? String == "MP3")
        #expect(config["speakingRate"] as? Double == 1.1)
        #expect(config["pitch"] as? Double == -2)
    }

    @Test func pitchIsOmittedForChirpVoices() {
        let body = GoogleCloudTTSService.requestBody(
            text: "x", voice: VoiceSelection(languageCode: "en-GB", name: "en-GB-Chirp3-HD-Charon", pitch: 3))
        #expect((body["audioConfig"] as? [String: Any])?["pitch"] == nil)
    }

    @Test func rejectsTextOverLimit() async throws {
        let (service, _) = ttsService { _ in (200, Data()) }
        await #expect(throws: TTSError.textTooLong(bytes: 5_001)) {
            try await service.synthesize(String(repeating: "a", count: 5_001), voice: studioQ)
        }
    }

    @Test func mapsGoogleErrors() {
        let invalid = Data(#"{"error":{"code":400,"message":"API key not valid. Please pass a valid API key.","status":"INVALID_ARGUMENT","details":[{"reason":"API_KEY_INVALID"}]}}"#.utf8)
        #expect(GoogleCloudTTSService.mapError(status: 400, body: invalid) == .invalidCredentials("API key not valid. Please pass a valid API key."))
        let denied = Data(#"{"error":{"code":403,"message":"Cloud Text-to-Speech API has not been used in project 1 before or it is disabled.","status":"PERMISSION_DENIED"}}"#.utf8)
        if case .permissionDenied = GoogleCloudTTSService.mapError(status: 403, body: denied) {} else { Issue.record("expected permissionDenied") }
        let quota = Data(#"{"error":{"code":429,"message":"Quota exceeded","status":"RESOURCE_EXHAUSTED"}}"#.utf8)
        #expect(GoogleCloudTTSService.mapError(status: 429, body: quota) == .quotaExceeded("Quota exceeded"))
        let pitch = Data(#"{"error":{"code":400,"message":"This voice does not support pitch parameters at this time."}}"#.utf8)
        if case .invalidRequest = GoogleCloudTTSService.mapError(status: 400, body: pitch) {} else { Issue.record("expected invalidRequest") }
        if case .server(503, _) = GoogleCloudTTSService.mapError(status: 503, body: Data("oops".utf8)) {} else { Issue.record("expected server") }
    }

    @Test func descriptionMasksKey() {
        let s = String(describing: GoogleCloudTTSService(apiKey: "AIzaSyABCDEFGHIJKLMNOPQRSTUVWXYZ0123456"))
        #expect(!s.contains("ABCDEFGHIJ"))
    }
}

@Suite("Speech text")
struct SpeechTextTests {
    @Test func stripsMarkdown() {
        let md = """
        ## Findings
        - **Failure rate** rose to `3.4%`
        - See [the dashboard](https://example.com/x) or https://example.com/y
        ```
        let code = 1
        ```
        """
        let s = SpeechText.prepare(md)
        #expect(s == "Findings. Failure rate rose to 3.4%. See the dashboard or link.")
    }

    @Test func firstChunkIsOneSentenceAndChunksRespectLimit() {
        let text = (1...40).map { "Sentence number \($0) explains one finding in a clear way." }.joined(separator: " ")
        let chunks = SpeechText.chunks(text, maxBytes: 300)
        #expect(chunks.first == "Sentence number 1 explains one finding in a clear way.")
        #expect(chunks.allSatisfy { $0.utf8.count <= 300 })
        #expect(chunks.joined(separator: " ") == text)
    }

    @Test func splitsVeryLongSentences() {
        let long = Array(repeating: "word", count: 600).joined(separator: " ")
        let chunks = SpeechText.chunks(long, maxBytes: 500)
        #expect(chunks.count > 1)
        #expect(chunks.allSatisfy { $0.utf8.count <= 500 })
        #expect(chunks.joined(separator: " ") == long)
    }

    @Test func emptyTextHasNoChunks() {
        #expect(SpeechText.chunks(SpeechText.prepare("   \n ")).isEmpty)
    }
}

@Suite("Speech policy")
struct SpeechPolicyTests {
    @Test func cloudOnlyWhenAllowed() {
        var s = AppSettings()
        #expect(SpeechPolicy.decide(settings: s, hasCloudKey: true).mode == .googleCloud)
        #expect(SpeechPolicy.decide(settings: s, hasCloudKey: false).mode == .localSystem)
        s.privacy.localOnlyMode = true
        let d = SpeechPolicy.decide(settings: s, hasCloudKey: true)
        #expect(d.mode == .localSystem && d.reason?.contains("Local-only") == true)
        s.voice.fallbackToLocal = false
        #expect(SpeechPolicy.decide(settings: s, hasCloudKey: true).mode == .textOnly)
        s.privacy.localOnlyMode = false
        #expect(SpeechPolicy.decide(settings: s, hasCloudKey: true, confidentialMeeting: true).mode == .textOnly)
    }

    @Test func localModeNeverBecomesCloud() {
        var s = AppSettings()
        s.voice.mode = .localSystem
        #expect(SpeechPolicy.decide(settings: s, hasCloudKey: true).mode == .localSystem)
        s.voice.mode = .textOnly
        #expect(SpeechPolicy.decide(settings: s, hasCloudKey: true).mode == .textOnly)
    }
}

// MARK: - Engine with test doubles

private final class FakeSynth: SpeechSynthesizing {
    let calls = Mutex<[String]>([])
    let failOnCall: Int?
    init(failOnCall: Int? = nil) { self.failOnCall = failOnCall }
    func synthesize(_ text: String, voice: VoiceSelection) async throws -> SynthesizedAudio {
        let n = calls.withLock { $0.append(text); return $0.count }
        if let failOnCall, n >= failOnCall { throw TTSError.quotaExceeded("test quota") }
        return SynthesizedAudio(data: Data(text.utf8), encoding: voice.encoding, latencyMs: 1, characters: text.count)
    }
}

@MainActor
private final class FakePlayer: AudioClipPlaying {
    var played: [String] = []
    var block = false
    var stopped = 0
    private var waiter: CheckedContinuation<Void, Error>?
    func play(_ data: Data, volume: Float) async throws {
        played.append(String(decoding: data, as: UTF8.self))
        if block {
            try await withCheckedThrowingContinuation { waiter = $0 }
        }
    }
    func stop() {
        stopped += 1
        waiter?.resume(throwing: CancellationError())
        waiter = nil
    }
}

@MainActor
private final class FakeLocal: LocalSpeaking {
    var spoken: [String] = []
    func speak(_ text: String, languageCode: String, rate: Double, volume: Float) async throws { spoken.append(text) }
    func stop() {}
}

private let threeSentences = "First point. Second point is here. Third point closes."

@Suite("Speech engine")
@MainActor
struct SpeechEngineTests {
    @Test func playsAllChunksInOrderThroughCloud() async {
        let player = FakePlayer(), local = FakeLocal()
        let engine = SpeechEngine(player: player, local: local)
        let synth = FakeSynth()
        await engine.speakAndWait(SpeechRequest(text: threeSentences, mode: .googleCloud, cloud: synth, voice: studioQ))
        #expect(player.played.joined(separator: " ") == threeSentences)
        #expect(player.played.first == "First point.")
        #expect(local.spoken.isEmpty)
        #expect(engine.state == .idle)
        #expect(engine.timeToFirstAudioMs != nil)
    }

    @Test func fallsBackToLocalVoiceOnCloudFailure() async {
        let player = FakePlayer(), local = FakeLocal()
        let engine = SpeechEngine(player: player, local: local)
        let synth = FakeSynth(failOnCall: 2)
        await engine.speakAndWait(SpeechRequest(text: threeSentences, mode: .googleCloud, cloud: synth, voice: studioQ))
        #expect(player.played == ["First point."])
        #expect(local.spoken == ["Second point is here. Third point closes."])
        #expect(engine.notice != nil)
        #expect(engine.lastError?.contains("quota") == true)
    }

    @Test func noFallbackWhenDisabled() async {
        let player = FakePlayer(), local = FakeLocal()
        let engine = SpeechEngine(player: player, local: local)
        await engine.speakAndWait(SpeechRequest(text: threeSentences, mode: .googleCloud, cloud: FakeSynth(failOnCall: 1),
                                                voice: studioQ, fallbackToLocal: false))
        #expect(player.played.isEmpty && local.spoken.isEmpty)
        #expect(engine.lastError != nil)
    }

    @Test func stopInterruptsImmediatelyAndDropsQueue() async throws {
        let player = FakePlayer(), local = FakeLocal()
        player.block = true
        let engine = SpeechEngine(player: player, local: local)
        engine.speak(SpeechRequest(text: threeSentences, mode: .googleCloud, cloud: FakeSynth(), voice: studioQ))
        for _ in 0..<100 where player.played.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(engine.state == .speaking(.googleCloud))
        engine.stop()
        #expect(engine.state == .idle)
        try await Task.sleep(for: .milliseconds(50))
        #expect(player.played == ["First point."])
        #expect(player.stopped >= 1)
    }

    @Test func newSpeechInterruptsPrevious() async throws {
        let player = FakePlayer(), local = FakeLocal()
        player.block = true
        let engine = SpeechEngine(player: player, local: local)
        engine.speak(SpeechRequest(text: "Old answer. More old text.", mode: .googleCloud, cloud: FakeSynth(), voice: studioQ))
        for _ in 0..<100 where player.played.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        player.block = false
        await engine.speakAndWait(SpeechRequest(text: "New answer.", mode: .googleCloud, cloud: FakeSynth(), voice: studioQ))
        #expect(player.played == ["Old answer.", "New answer."])
    }

    @Test func localAndTextOnlyModesNeverCallCloud() async {
        let player = FakePlayer(), local = FakeLocal()
        let engine = SpeechEngine(player: player, local: local)
        let synth = FakeSynth()
        await engine.speakAndWait(SpeechRequest(text: threeSentences, mode: .localSystem, cloud: synth, voice: studioQ))
        await engine.speakAndWait(SpeechRequest(text: threeSentences, mode: .textOnly, cloud: synth, voice: studioQ))
        #expect(synth.calls.withLock { $0.isEmpty })
        #expect(player.played.isEmpty)
        #expect(local.spoken.joined(separator: " ") == threeSentences)
    }
}

// MARK: - Integration (real Google Cloud TTS). Key only via environment variable:
//   MEETMIND_GOOGLE_TTS_KEY=… swift test --filter GoogleTTSIntegrationTests

private let liveKey = ProcessInfo.processInfo.environment["MEETMIND_GOOGLE_TTS_KEY"]

@Suite("Google TTS integration", .enabled(if: liveKey != nil), .serialized)
struct GoogleTTSIntegrationTests {
    let service = GoogleCloudTTSService(apiKey: liveKey ?? "")

    @Test func englishVoicesIncludeStudioQ() async throws {
        let us = try await service.listVoices(languageCode: "en-US")
        let gb = try await service.listVoices(languageCode: "en-GB")
        print("VOICES en-US=\(us.count) en-GB=\(gb.count) first=\(us.prefix(3).map(\.name))")
        #expect(us.contains { $0.name == "en-US-Studio-Q" })
        #expect(us.allSatisfy { !$0.isGeminiVoice })
        #expect(!gb.isEmpty)
    }

    @Test(arguments: TTSAudioEncoding.allCases)
    func synthesizesPlayableAudio(encoding: TTSAudioEncoding) async throws {
        var voice = VoiceSelection(languageCode: "en-US", name: "en-US-Studio-Q")
        voice.encoding = encoding
        let audio = try await service.synthesize("Good morning. The failure rate rose this month.", voice: voice)
        let playable = await AudioClipPlayer.canDecode(audio.data)
        print("SYNTH \(encoding.rawValue) bytes=\(audio.data.count) latency=\(Int(audio.latencyMs))ms decodable=\(playable)")
        #expect(audio.data.count > 1_000)
        if encoding != .oggOpus { #expect(playable) }
    }

    @Test func chirpVoiceWithPitchSettingStillWorks() async throws {
        let voice = VoiceSelection(languageCode: "en-GB", name: "en-GB-Chirp3-HD-Charon", pitch: 4)
        let audio = try await service.synthesize("Pitch is ignored for this voice.", voice: voice)
        #expect(audio.data.count > 1_000)
    }

    @Test func invalidKeyIsReported() async throws {
        let bad = GoogleCloudTTSService(apiKey: "AIzaInvalidKeyForTesting0000000000000")
        do {
            _ = try await bad.listVoices(languageCode: "en-US")
            Issue.record("expected failure")
        } catch let error as TTSError {
            print("INVALID KEY → \(error)")
            if case .invalidCredentials = error {} else { Issue.record("unexpected \(error)") }
        }
    }
}

@Suite("Speech queue")
@MainActor
struct SpeechQueueTests {
    @Test func queuedAnswerWaitsForCurrentOneToFinish() async throws {
        let player = FakePlayer(), local = FakeLocal()
        let engine = SpeechEngine(player: player, local: local)
        engine.enqueue(SpeechRequest(text: "First answer. It has two sentences.", mode: .googleCloud, cloud: FakeSynth(), voice: studioQ))
        engine.enqueue(SpeechRequest(text: "Second answer.", mode: .googleCloud, cloud: FakeSynth(), voice: studioQ))
        for _ in 0..<200 where player.played.count < 3 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(player.played == ["First answer.", "It has two sentences.", "Second answer."]) // nothing cut off
        #expect(player.stopped == 0)
    }

    @Test func listeningDefaultsNeverInterrupt() {
        #expect(ListeningSettings().bargeIn == false)
        #expect(MeetingOptions(title: "x").interruptWhenSomeoneSpeaks == false)
    }
}

@MainActor
private final class SlowPlayer: AudioClipPlaying {
    var played: [String] = []
    func play(_ data: Data, volume: Float) async throws {
        played.append(String(decoding: data, as: UTF8.self))
        try await Task.sleep(for: .milliseconds(60))
    }
    func stop() {}
}

@Suite("Speech queue timing")
@MainActor
struct SpeechQueueTimingTests {
    @Test func eachQueuedAnswerPlaysExactlyOnce() async throws {
        let player = SlowPlayer()
        let engine = SpeechEngine(player: player, local: FakeLocal())
        engine.enqueue(SpeechRequest(text: "A one. A two.", mode: .googleCloud, cloud: FakeSynth(), voice: studioQ))
        try await Task.sleep(for: .milliseconds(30))
        engine.enqueue(SpeechRequest(text: "B one. B two.", mode: .googleCloud, cloud: FakeSynth(), voice: studioQ))
        try await Task.sleep(for: .milliseconds(200))
        engine.enqueue(SpeechRequest(text: "C one. C two.", mode: .googleCloud, cloud: FakeSynth(), voice: studioQ))
        try await Task.sleep(for: .milliseconds(80))
        engine.enqueue(SpeechRequest(text: "D one. D two.", mode: .googleCloud, cloud: FakeSynth(), voice: studioQ))
        for _ in 0..<200 where engine.isActive { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(300))
        print("PLAYED \(player.played)")
        #expect(player.played == ["A one.", "A two.", "B one.", "B two.", "C one.", "C two.", "D one.", "D two."])
    }
}
