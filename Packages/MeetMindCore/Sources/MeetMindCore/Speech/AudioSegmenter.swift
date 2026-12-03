import Foundation

public enum AudioSource: String, Codable, Sendable, CaseIterable {
    /// The local microphone (the MeetMind user).
    case microphone
    /// Computer / meeting-app audio (remote participants).
    case meeting
    /// An imported recording.
    case file
}

public struct AudioSegment: Sendable {
    public let source: AudioSource
    /// Seconds since the capture started.
    public let startTime: TimeInterval
    public let samples: [Float]
    public let sampleRate: Double

    public var duration: TimeInterval { Double(samples.count) / sampleRate }
}

/// Energy-based voice activity detection with an adaptive noise floor. Turns a continuous
/// 16 kHz mono stream into utterance-sized segments for Whisper.
public struct AudioSegmenter: Sendable {
    public struct Configuration: Sendable {
        public var sampleRate: Double = 16_000
        public var frameMs: Double = 30
        public var minSpeechMs: Double = 270
        public var endSilenceMs: Double = 750
        public var maxSegmentSeconds: Double = 14
        public var preRollMs: Double = 300
        public var thresholdMultiplier: Float = 3
        public var minimumRMS: Float = 0.008
        /// 0.5 = less sensitive (ignores distant voices), 2 = more sensitive.
        public var sensitivity: Float = 1
        /// Window for the adaptive noise floor (10th percentile of recent frame energy). Stationary
        /// noise such as fans or air conditioning therefore never counts as speech.
        public var noiseWindowSeconds: Double = 2.5
        public init() {}
    }

    public enum Event: Sendable {
        case speechStarted(TimeInterval)
        case segment(AudioSegment)
    }

    public let source: AudioSource
    public let configuration: Configuration
    private let frameSize: Int
    private var pending: [Float] = []
    private var processedSamples = 0
    private var noiseFloor: Float = 0.004
    private var energyHistory: [Float] = []
    private var preRoll: [[Float]] = []
    private var candidate: [[Float]] = []
    private var candidateFlags: [Bool] = []
    private var candidateVoiced: Int { candidateFlags.filter { $0 }.count }
    private var candidateGap = 0
    private var current: [Float] = []
    private var currentStart: TimeInterval = 0
    private var silenceFrames = 0
    private var speaking = false
    public private(set) var lastRMS: Float = 0

    public init(source: AudioSource, configuration: Configuration = Configuration()) {
        self.source = source
        self.configuration = configuration
        self.frameSize = Int(configuration.sampleRate * configuration.frameMs / 1_000)
    }

    private func frames(_ ms: Double) -> Int { max(1, Int((ms / configuration.frameMs).rounded())) }

    public var isSpeaking: Bool { speaking }

    /// Duration of the utterance in progress (0 when silent).
    public var currentSpeechDuration: TimeInterval {
        speaking ? Double(current.count) / configuration.sampleRate : 0
    }

    public var currentNoiseFloor: Float { noiseFloor }

    public mutating func process(_ samples: [Float]) -> [Event] {
        pending.append(contentsOf: samples)
        var events: [Event] = []
        var offset = 0
        while pending.count - offset >= frameSize {
            let frame = Array(pending[offset..<(offset + frameSize)])
            offset += frameSize
            events.append(contentsOf: handle(frame))
            processedSamples += frameSize
        }
        pending.removeFirst(offset)
        return events
    }

    /// Emits any in-progress speech (call when capture stops).
    public mutating func flush() -> [Event] {
        guard speaking, !current.isEmpty else { return [] }
        defer { resetSpeech() }
        return [.segment(AudioSegment(source: source, startTime: currentStart, samples: current, sampleRate: configuration.sampleRate))]
    }

    private mutating func handle(_ frame: [Float]) -> [Event] {
        let rms = Self.rms(frame)
        lastRMS = rms
        updateNoiseFloor(rms)
        let sensitivity = max(0.25, configuration.sensitivity)
        let threshold = max(configuration.minimumRMS / sensitivity, noiseFloor * configuration.thresholdMultiplier / sensitivity)
        // The first ~300 ms calibrate the background level; nothing counts as speech yet.
        let isSpeech = rms > threshold && energyHistory.count >= 10
        let now = Double(processedSamples) / configuration.sampleRate

        if !speaking {
            // Speech onset: enough voiced frames, tolerating short gaps between syllables, with a
            // voiced ratio that rules out sparse impulses such as keyboard clicks.
            if isSpeech || (!candidate.isEmpty && candidateGap < frames(160)) {
                candidate.append(frame)
                candidateFlags.append(isSpeech)
                if isSpeech { candidateGap = 0 } else { candidateGap += 1 }
                let voicedRatio = Double(candidateVoiced) / Double(candidate.count)
                if candidateVoiced >= frames(configuration.minSpeechMs), voicedRatio >= 0.5 {
                    speaking = true
                    silenceFrames = 0
                    let roll = preRoll.suffix(frames(configuration.preRollMs))
                    current = (roll + candidate).flatMap { $0 }
                    currentStart = max(0, now - Double(current.count - frame.count) / configuration.sampleRate)
                    candidate = []
                    candidateFlags = []
                    candidateGap = 0
                    preRoll = []
                    return [.speechStarted(currentStart)]
                }
                if candidate.count > frames(configuration.minSpeechMs * 4) { // drifting sparse noise
                    candidate.removeFirst()
                    candidateFlags.removeFirst()
                }
            } else {
                // Candidate was a blip; keep it as pre-roll context.
                preRoll.append(contentsOf: candidate)
                candidate = []
                candidateFlags = []
                candidateGap = 0
                preRoll.append(frame)
                if preRoll.count > frames(configuration.preRollMs) { preRoll.removeFirst(preRoll.count - frames(configuration.preRollMs)) }
            }
            return []
        }

        current.append(contentsOf: frame)
        silenceFrames = isSpeech ? 0 : silenceFrames + 1
        let tooLong = Double(current.count) / configuration.sampleRate >= configuration.maxSegmentSeconds
        if silenceFrames >= frames(configuration.endSilenceMs) || tooLong {
            // Trim most of the trailing silence, keep a short tail for natural endings.
            let trim = max(0, silenceFrames - frames(200)) * frameSize
            let samples = Array(current.dropLast(min(trim, current.count)))
            let segment = AudioSegment(source: source, startTime: currentStart, samples: samples, sampleRate: configuration.sampleRate)
            let continueSpeaking = tooLong && silenceFrames == 0
            resetSpeech()
            if continueSpeaking {
                speaking = true
                currentStart = now + configuration.frameMs / 1_000
            }
            return [.segment(segment)]
        }
        return []
    }

    /// Minimum-statistics noise estimate: the 10th percentile of recent frame energy. Natural
    /// speech has pauses, so the low percentile tracks the background, not the voice.
    private mutating func updateNoiseFloor(_ rms: Float) {
        energyHistory.append(rms)
        let window = max(10, Int(configuration.noiseWindowSeconds * 1_000 / configuration.frameMs))
        if energyHistory.count > window { energyHistory.removeFirst(energyHistory.count - window) }
        guard energyHistory.count >= 10 else { return }
        let sorted = energyHistory.sorted()
        noiseFloor = max(0.0005, sorted[sorted.count / 10])
    }

    private mutating func resetSpeech() {
        speaking = false
        current = []
        silenceFrames = 0
    }

    static func rms(_ frame: [Float]) -> Float {
        guard !frame.isEmpty else { return 0 }
        var sum: Float = 0
        for s in frame { sum += s * s }
        return (sum / Float(frame.count)).squareRoot()
    }
}

public enum WAVEncoder {
    /// 16-bit PCM mono WAV.
    public static func encode(_ samples: [Float], sampleRate: Int = 16_000) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        let byteCount = samples.count * 2
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + byteCount))
        data.append(contentsOf: Array("WAVE".utf8)); data.append(contentsOf: Array("fmt ".utf8))
        append(UInt32(16)); append(UInt16(1)); append(UInt16(1)); append(UInt32(sampleRate))
        append(UInt32(sampleRate * 2)); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(UInt32(byteCount))
        data.reserveCapacity(data.count + byteCount)
        for s in samples {
            append(Int16((max(-1, min(1, s)) * Float(Int16.max)).rounded()))
        }
        return data
    }
}
