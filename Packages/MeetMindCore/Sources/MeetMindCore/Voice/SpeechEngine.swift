import AVFoundation
import Foundation
import Observation

// MARK: - Policy

/// Decides which speech engine may be used. Cloud speech is never chosen when it is not allowed,
/// and any downgrade is reported with a reason. Nothing switches to the cloud on its own.
public enum SpeechPolicy {
    public struct Decision: Equatable, Sendable {
        public let mode: SpeechOutputMode
        public let reason: String?

        public init(mode: SpeechOutputMode, reason: String?) {
            self.mode = mode
            self.reason = reason
        }
    }

    public static func decide(settings: AppSettings, hasCloudKey: Bool, confidentialMeeting: Bool = false) -> Decision {
        let voice = settings.voice
        guard voice.mode == .googleCloud else { return Decision(mode: voice.mode, reason: nil) }
        let blocker: String? =
            settings.privacy.localOnlyMode ? "Local-only mode is on"
            : confidentialMeeting ? "This meeting is marked confidential"
            : !hasCloudKey ? "No Google Cloud API key is configured"
            : nil
        guard let blocker else { return Decision(mode: .googleCloud, reason: nil) }
        return voice.fallbackToLocal
            ? Decision(mode: .localSystem, reason: "\(blocker): using the macOS voice.")
            : Decision(mode: .textOnly, reason: "\(blocker): speech is off.")
    }
}

// MARK: - Playback abstractions

@MainActor
public protocol AudioClipPlaying: AnyObject {
    /// Plays the clip to completion; throws `CancellationError` if stopped.
    func play(_ data: Data, volume: Float) async throws
    func stop()
}

@MainActor
public protocol LocalSpeaking: AnyObject {
    func speak(_ text: String, languageCode: String, rate: Double, volume: Float) async throws
    func stop()
}

public enum SpeechEngineKind: String, Sendable {
    case googleCloud = "Google Cloud TTS"
    case local = "macOS voice"
}

public enum SpeechState: Equatable, Sendable {
    case idle
    case preparing
    case speaking(SpeechEngineKind)
}

public struct SpeechRequest: Sendable {
    public var text: String
    public var mode: SpeechOutputMode
    public var cloud: (any SpeechSynthesizing)?
    public var voice: VoiceSelection
    public var volume: Float
    public var fallbackToLocal: Bool

    public init(text: String, mode: SpeechOutputMode, cloud: (any SpeechSynthesizing)?, voice: VoiceSelection,
                volume: Float = 1, fallbackToLocal: Bool = true) {
        self.text = text
        self.mode = mode
        self.cloud = cloud
        self.voice = voice
        self.volume = volume
        self.fallbackToLocal = fallbackToLocal
    }
}

// MARK: - Engine

/// Speech queue with sentence chunking, one-chunk prefetch, no overlapping audio and
/// immediate interruption. A new `speak` call interrupts the current one.
@MainActor
@Observable
public final class SpeechEngine {
    public private(set) var state: SpeechState = .idle
    public private(set) var lastError: String?
    /// Informational message, e.g. after a fallback to the local voice.
    public private(set) var notice: String?
    /// Time from request to first audio, Google Cloud only.
    public private(set) var timeToFirstAudioMs: Double?
    public private(set) var spokenChunks = 0

    private let player: any AudioClipPlaying
    private let local: any LocalSpeaking
    /// When set (e.g. while listening with echo cancellation), cloud speech plays through this
    /// player so the echo canceller can remove it from the microphone signal.
    public var playbackOverride: (any AudioClipPlaying)? {
        didSet { if oldValue !== playbackOverride { oldValue?.stop() } }
    }
    /// Text spoken in the last minute (used to filter acoustic echo from transcripts).
    public private(set) var recentlySpoken: [(text: String, at: Date)] = []
    private var task: Task<Void, Never>?
    private var queued: [Task<Void, Never>] = []
    private var generation = 0
    private let log = Log("speech")

    public init(player: any AudioClipPlaying = AudioClipPlayer(), local: any LocalSpeaking = SystemSpeaker()) {
        self.player = player
        self.local = local
    }

    public var isActive: Bool { state != .idle }

    public func speak(_ request: SpeechRequest) {
        stop()
        generation += 1
        let current = generation
        lastError = nil
        notice = nil
        spokenChunks = 0
        task = Task {
            await run(request)
            if current == generation { state = .idle; task = nil }
        }
    }

    /// Speaks after anything currently being said has finished (no interruption).
    public func enqueue(_ request: SpeechRequest) {
        guard isActive || task != nil else { speak(request); return }
        let previous = task
        generation += 1
        let current = generation
        // Synthesise the first sentence now, while the previous speech is still playing, so the
        // next sentence starts without a gap.
        let prefetched = Self.prefetchFirstChunk(request)
        let next = Task {
            await previous?.value
            guard !Task.isCancelled else { prefetched?.cancel(); return }
            lastError = nil
            notice = nil
            await run(request, prefetched: prefetched)
            if current == generation { state = .idle; task = nil; queued = [] }
        }
        if let previous { queued.append(previous) }
        task = next
    }

    /// Speaks and waits for completion (used by "Test voice" and tests).
    public func speakAndWait(_ request: SpeechRequest) async {
        speak(request)
        await task?.value
    }

    /// Stops playback immediately and drops queued speech.
    public func stop() {
        guard task != nil || state != .idle else { return }
        task?.cancel()
        task = nil
        for t in queued { t.cancel() }
        queued = []
        player.stop()
        playbackOverride?.stop()
        local.stop()
        state = .idle
    }

    private static func prefetchFirstChunk(_ request: SpeechRequest) -> Task<SynthesizedAudio, Error>? {
        guard request.mode == .googleCloud, let cloud = request.cloud,
              let first = SpeechText.chunks(SpeechText.prepare(request.text)).first else { return nil }
        let voice = request.voice
        return Task { try await cloud.synthesize(first, voice: voice) }
    }

    private func run(_ request: SpeechRequest, prefetched: Task<SynthesizedAudio, Error>? = nil) async {
        let chunks = SpeechText.chunks(SpeechText.prepare(request.text))
        guard !chunks.isEmpty else { return }
        let now = Date()
        recentlySpoken = recentlySpoken.filter { now.timeIntervalSince($0.at) < 60 } + [(SpeechText.prepare(request.text), now)]
        switch request.mode {
        case .textOnly:
            return
        case .localSystem:
            await speakLocally(chunks[...], request)
        case .googleCloud:
            guard let cloud = request.cloud else {
                lastError = TTSError.missingCredentials.localizedDescription
                if request.fallbackToLocal { await speakLocally(chunks[...], request) }
                return
            }
            await speakWithCloud(chunks, cloud: cloud, request, prefetched: prefetched)
        }
    }

    private func speakWithCloud(_ chunks: [String], cloud: any SpeechSynthesizing, _ request: SpeechRequest,
                                prefetched: Task<SynthesizedAudio, Error>? = nil) async {
        state = .preparing
        let started = ContinuousClock.now
        let voice = request.voice
        var pending: Task<SynthesizedAudio, Error>? = prefetched ?? Task { [first = chunks[0]] in
            try await cloud.synthesize(first, voice: voice)
        }
        defer { pending?.cancel() }
        var index = 0
        while index < chunks.count, let current = pending {
            let audio: SynthesizedAudio
            do {
                audio = try await current.value
            } catch {
                guard !Task.isCancelled else { return }
                lastError = error.localizedDescription
                log.warning("cloud synthesis failed at chunk \(index): \(error.localizedDescription)")
                if request.fallbackToLocal {
                    notice = "Google Cloud TTS failed. Continuing with the macOS voice."
                    await speakLocally(chunks[index...], request)
                }
                return
            }
            if index == 0 {
                let d = started.duration(to: .now)
                timeToFirstAudioMs = Double(d.components.seconds) * 1_000 + Double(d.components.attoseconds) / 1e15
            }
            pending = index + 1 < chunks.count
                ? Task { [next = chunks[index + 1]] in try await cloud.synthesize(next, voice: voice) }
                : nil
            state = .speaking(.googleCloud)
            do {
                try await (playbackOverride ?? player).play(audio.data, volume: request.volume)
            } catch {
                if !Task.isCancelled {
                    lastError = error.localizedDescription
                    log.warning("playback failed: \(error.localizedDescription)")
                }
                return
            }
            spokenChunks += 1
            index += 1
        }
    }

    private func speakLocally(_ chunks: ArraySlice<String>, _ request: SpeechRequest) async {
        state = .speaking(.local)
        for chunk in chunks {
            guard !Task.isCancelled else { return }
            do {
                try await local.speak(chunk, languageCode: request.voice.languageCode,
                                      rate: request.voice.speakingRate, volume: request.volume)
                spokenChunks += 1
            } catch {
                if !Task.isCancelled { lastError = error.localizedDescription }
                return
            }
        }
    }
}

// MARK: - AVFoundation implementations

/// Plays one encoded clip (MP3 / WAV / supported formats) with AVAudioPlayer.
@MainActor
public final class AudioClipPlayer: NSObject, AudioClipPlaying, AVAudioPlayerDelegate {
    private var player: AVAudioPlayer?
    private var continuation: CheckedContinuation<Void, Error>?

    public override init() { super.init() }

    /// True if AVFoundation can decode `data` (used to validate encodings).
    public static func canDecode(_ data: Data) -> Bool {
        (try? AVAudioPlayer(data: data)).map { $0.duration > 0 } ?? false
    }

    public func play(_ data: Data, volume: Float) async throws {
        try Task.checkCancellation()
        let player: AVAudioPlayer
        do {
            player = try AVAudioPlayer(data: data)
        } catch {
            throw TTSError.playbackFailed(error.localizedDescription)
        }
        player.volume = volume
        player.delegate = self
        self.player = player
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                continuation = c
                if !player.play() { finish(TTSError.playbackFailed("the audio device refused to play")) }
            }
        } onCancel: {
            Task { @MainActor in self.stop() }
        }
    }

    public func stop() {
        player?.stop()
        finish(CancellationError())
    }

    private func finish(_ error: Error?) {
        guard let c = continuation else { return }
        continuation = nil
        player = nil
        if let error { c.resume(throwing: error) } else { c.resume() }
    }

    nonisolated public func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.finish(flag ? nil : TTSError.playbackFailed("decoding interrupted")) }
    }

    nonisolated public func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let message = error?.localizedDescription ?? "decode error"
        Task { @MainActor in self.finish(TTSError.playbackFailed(message)) }
    }
}

/// Local, offline speech with the best installed macOS voice for the language.
@MainActor
public final class SystemSpeaker: NSObject, LocalSpeaking, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var continuation: CheckedContinuation<Void, Error>?

    public override init() {
        super.init()
        synthesizer.delegate = self
    }

    public static func bestVoice(for languageCode: String) -> AVSpeechSynthesisVoice? {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language == languageCode }
            .max { $0.quality.rawValue < $1.quality.rawValue }
            ?? AVSpeechSynthesisVoice(language: languageCode)
    }

    public func speak(_ text: String, languageCode: String, rate: Double, volume: Float) async throws {
        try Task.checkCancellation()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = Self.bestVoice(for: languageCode)
        utterance.rate = min(max(AVSpeechUtteranceDefaultSpeechRate * Float(rate), AVSpeechUtteranceMinimumSpeechRate),
                             AVSpeechUtteranceMaximumSpeechRate)
        utterance.volume = volume
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                continuation = c
                synthesizer.speak(utterance)
            }
        } onCancel: {
            Task { @MainActor in self.stop() }
        }
    }

    public func stop() {
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
        finish(CancellationError())
    }

    private func finish(_ error: Error?) {
        guard let c = continuation else { return }
        continuation = nil
        if let error { c.resume(throwing: error) } else { c.resume() }
    }

    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finish(nil) }
    }

    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finish(CancellationError()) }
    }
}
