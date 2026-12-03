import Foundation
import Synchronization
import Testing
@testable import MeetMindCore

private func tone(seconds: Double, amplitude: Float, frequency: Float = 220) -> [Float] {
    (0..<Int(seconds * 16_000)).map { amplitude * sin(2 * .pi * frequency * Float($0) / 16_000) }
}

private func silence(_ seconds: Double, noise: Float = 0.0008) -> [Float] {
    (0..<Int(seconds * 16_000)).map { _ in Float.random(in: -noise...noise) }
}

@Suite("Audio segmentation")
struct AudioSegmenterTests {
    @Test func detectsTwoUtterancesSeparatedBySilence() {
        var segmenter = AudioSegmenter(source: .meeting)
        let audio = silence(1) + tone(seconds: 1.2, amplitude: 0.2) + silence(1.2) + tone(seconds: 0.8, amplitude: 0.2) + silence(1.2)
        var starts = 0
        var segments: [AudioSegment] = []
        var i = 0
        while i < audio.count { // feed in irregular chunk sizes like real capture
            let n = min(1_365, audio.count - i)
            for e in segmenter.process(Array(audio[i..<(i + n)])) {
                switch e {
                case .speechStarted: starts += 1
                case .segment(let s): segments.append(s)
                }
            }
            i += n
        }
        #expect(starts == 2)
        #expect(segments.count == 2)
        #expect(abs(segments[0].startTime - 1.0) < 0.4)
        #expect(segments[0].duration > 1.1 && segments[0].duration < 1.8)
        #expect(abs(segments[1].startTime - 3.4) < 0.4)
    }

    @Test func ignoresShortClicksAndQuietNoise() {
        var segmenter = AudioSegmenter(source: .microphone)
        let audio = silence(1) + tone(seconds: 0.08, amplitude: 0.3) + silence(1) + silence(1, noise: 0.004)
        #expect(segmenter.process(audio).isEmpty)
        #expect(segmenter.flush().isEmpty)
    }

    @Test func splitsVeryLongSpeech() {
        var config = AudioSegmenter.Configuration()
        config.maxSegmentSeconds = 3
        var segmenter = AudioSegmenter(source: .meeting, configuration: config)
        let events = segmenter.process(silence(0.5) + syllables(7, 0.3)) + segmenter.flush()
        let segments = events.compactMap { if case .segment(let s) = $0 { s } else { nil } }
        #expect(segments.count >= 2)
        #expect(segments.allSatisfy { $0.duration <= 3.1 })
    }

    @Test func wavHeaderIsValid() {
        let wav = WAVEncoder.encode([0, 0.5, -0.5, 1])
        #expect(wav.count == 44 + 8)
        #expect(String(decoding: wav.prefix(4), as: UTF8.self) == "RIFF")
        #expect(String(decoding: wav[8..<12], as: UTF8.self) == "WAVE")
    }
}

@Suite("Wake word & transcript")
struct WakeWordTests {
    @Test func detectsNameAndQuestion() {
        #expect(WakeWord.detect("MeetMind, what was the failure rate last month?")?.question == "what was the failure rate last month")
        #expect(WakeWord.detect("Okay so Meet Mind can you summarise the decisions")?.question == "can you summarise the decisions")
        #expect(WakeWord.detect("Hey meat mind. What do you think?")?.question == "What do you think")
        #expect(WakeWord.detect("MeetMind?")?.question == "")
        #expect(WakeWord.detect("Let's meet tomorrow to discuss the mind map") == nil)
    }

    @Test func cleansWhisperArtefacts() {
        #expect(TranscriptCleaner.clean(" [BLANK_AUDIO] ") == "")
        #expect(TranscriptCleaner.clean("Thank you.") == "")
        #expect(TranscriptCleaner.clean("(music) The rate rose [inaudible] sharply.") == "The rate rose sharply.")
    }

    @Test func transcriptContextKeepsNewest() {
        let mid = UUID()
        let entries = (0..<200).map { TranscriptEntry(meetingID: mid, source: $0.isMultiple(of: 2) ? .you : .meeting,
                                                       offset: Double($0 * 10), duration: 5, text: "Line \($0) about the release.") }
        let context = MeetingAssistant.transcriptContext(entries, budgetCharacters: 500)
        #expect(context.hasSuffix("Meeting: Line 199 about the release."))
        #expect(!context.contains("Line 0 "))
        #expect(context.contains("[33:10]"))
    }
}

@Suite("Meeting store")
struct MeetingStoreTests {
    @Test func storesSearchesAndPurgesMeetings() async throws {
        let db = try await makeMigratedDatabase()
        let repo = MeetingRepository(database: db)
        let m = try await repo.create(title: "Mobile banking review", mode: .interactive, audioSource: "test", consent: true)
        try await repo.append(TranscriptEntry(meetingID: m.id, source: .meeting, offset: 1, duration: 2,
                                              text: "Card payment failures doubled on Android after the October release."))
        try await repo.append(TranscriptEntry(meetingID: m.id, source: .you, offset: 4, duration: 2, text: "Let's check the error codes."))
        try await repo.end(m.id)

        #expect(try await repo.entries(in: m.id).count == 2)
        #expect(try await repo.meeting(m.id)?.endedAt != nil)
        let hits = try await repo.search("android failures")
        #expect(hits.count == 1)
        #expect(hits.first?.0.title == "Mobile banking review")
        #expect(try await repo.search("nonexistentword").isEmpty)

        #expect(try await repo.purge(olderThanDays: 1) == 0)
        try await repo.delete(m.id)
        #expect(try await repo.entries(in: m.id).isEmpty)
        #expect(try await repo.search("android").isEmpty) // FTS stays in sync on delete
    }

    @Test func liveMeetingRequiresConsent() async throws {
        let db = try await makeMigratedDatabase()
        let session = await MeetingSession(
            repository: MeetingRepository(database: db),
            whisperProvider: { throw WhisperError.notRunning },
            hooks: MeetingHooks(answer: { _, _, _ in MeetingAnswer(text: "") }, speak: { _ in }, stopSpeaking: {}, isSpeaking: { false }))
        await session.start(MeetingOptions(title: "No consent"))
        if case .failed(let message) = await session.state { #expect(message.contains("AI assistant")) } else { Issue.record("expected failure") }
    }
}

// MARK: - Integration: real whisper.cpp server + macOS-generated speech. MEETMIND_INTEGRATION=1

private func makeSpeechFile(_ text: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("meetmind-\(UUID().uuidString).aiff")
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    p.arguments = ["-v", "Samantha", "-o", url.path, text]
    try p.run()
    p.waitUntilExit()
    return url
}

@Suite("Whisper integration", .enabled(if: integrationEnabled), .serialized)
struct WhisperIntegrationTests {
    static let paths = try! AppPaths.standard()

    @Test func transcribesGeneratedSpeech() async throws {
        let server = WhisperServer(configuration: try WhisperServer.configuration(paths: Self.paths))
        let start = ContinuousClock.now
        try await server.start()
        print("WHISPER start=\(start.duration(to: .now))")
        defer { Task { await server.stop() } }

        let file = try makeSpeechFile("The mobile banking transaction failure rate increased significantly this month.")
        defer { try? FileManager.default.removeItem(at: file) }
        let samples = try AudioFileReader.readSamples(from: file)
        #expect(samples.count > 16_000)
        let result = try await server.transcribe(samples: samples)
        print("WHISPER text=\(result.text) latency=\(Int(result.latencyMs))ms audio=\(String(format: "%.1f", Double(samples.count) / 16_000))s")
        let lower = result.text.lowercased()
        #expect(lower.contains("mobile banking"))
        #expect(lower.contains("failure rate"))
        await server.stop()
    }

    @Test func importedRecordingDetectsWakeWordQuestionPipeline() async throws {
        let server = WhisperServer(configuration: try WhisperServer.configuration(paths: Self.paths))
        try await server.start()
        let file = try makeSpeechFile("Good morning everyone. Transaction failures went up on Android. [[slnc 1200]] MeetMind, what could be causing the failures on Android?")
        defer { try? FileManager.default.removeItem(at: file) }
        let db = try await makeMigratedDatabase()
        let captured = Mutex<[TranscriptEntry]>([])
        let session = await MeetingSession(
            repository: MeetingRepository(database: db), whisperProvider: { server },
            hooks: MeetingHooks(answer: { _, _, _ in MeetingAnswer(text: "") }, speak: { _ in }, stopSpeaking: {}, isSpeaking: { false },
                                onEntry: { e in captured.withLock { $0.append(e) } }))
        await session.importRecording(file)
        let entries = await session.entries
        print("IMPORT entries=\(entries.map(\.text))")
        #expect(await session.state == .idle)
        #expect(entries.count >= 2)
        #expect(captured.withLock { $0.count } == entries.count)
        let question = entries.compactMap { WakeWord.detect($0.text) }.first
        print("WAKE question=\(question?.question ?? "nil")")
        #expect(question?.question.lowercased().contains("android") == true)
        await server.stop()
    }
}

@Suite("Whisper name hint", .enabled(if: integrationEnabled))
struct WhisperPromptTests {
    @Test func acceptsANameHint() async throws {
        let server = WhisperServer(configuration: try WhisperServer.configuration(paths: try AppPaths.standard()))
        try await server.start()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("nora-\(UUID().uuidString).aiff")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = ["-v", "Samantha", "-o", file.path, "Nora, what do you think about the dashboard?"]
        try p.run(); p.waitUntilExit()
        defer { try? FileManager.default.removeItem(at: file) }
        let result = try await server.transcribe(samples: try AudioFileReader.readSamples(from: file), prompt: "Meeting with an AI assistant called Nora.")
        print("NAME HINT → \(result.text)")
        #expect(result.text.contains("Nora"))
        await server.stop()
    }
}
