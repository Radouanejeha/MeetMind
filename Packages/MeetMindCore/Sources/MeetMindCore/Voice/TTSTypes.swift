import Foundation

public enum SpeechOutputMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case googleCloud, localSystem, textOnly

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .googleCloud: "Google Cloud TTS"
        case .localSystem: "macOS voice (local)"
        case .textOnly: "Text only"
        }
    }
}

public enum TTSAudioEncoding: String, Codable, Sendable, CaseIterable, Identifiable {
    case mp3 = "MP3"
    case linear16 = "LINEAR16"
    case oggOpus = "OGG_OPUS"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .mp3: "MP3"
        case .linear16: "LINEAR16 (WAV)"
        case .oggOpus: "OGG Opus"
        }
    }
}

/// A Google Cloud TTS voice as returned by `GET /v1/voices`.
public struct TTSVoice: Decodable, Sendable, Hashable, Identifiable {
    public let name: String
    public let languageCodes: [String]
    public let ssmlGender: String?
    public let naturalSampleRateHertz: Int?

    public var id: String { name }

    public init(name: String, languageCodes: [String], ssmlGender: String?, naturalSampleRateHertz: Int? = 24_000) {
        self.name = name
        self.languageCodes = languageCodes
        self.ssmlGender = ssmlGender
        self.naturalSampleRateHertz = naturalSampleRateHertz
    }

    private var parts: [Substring] { name.split(separator: "-") }

    /// Voices whose names lack the `xx-YY-Family-Variant` form (e.g. "Achernar") are Gemini-based
    /// and need a Gemini TTS model. They are excluded by design (no Gemini usage).
    public var isGeminiVoice: Bool { parts.count < 3 }

    /// e.g. "Studio", "Chirp3 HD", "Neural2".
    public var family: String {
        guard parts.count >= 4 else { return parts.count == 3 ? String(parts[2]) : "Other" }
        if parts[3] == "HD" { return "\(parts[2]) HD" }
        return String(parts[2])
    }

    public var variant: String { parts.last.map(String.init) ?? name }

    /// Chirp voices reject the `pitch` parameter (verified against the API on 2026-11-21).
    public var supportsPitch: Bool { !name.contains("Chirp") }

    public var gender: String { (ssmlGender ?? "").capitalized }

    public var displayName: String { "\(family) \(variant)" + (gender.isEmpty ? "" : " · \(gender)") }

    /// Lower = more suitable for professional speech.
    public var qualityRank: Int {
        switch family {
        case "Studio": 0
        case "Chirp3 HD": 1
        case "Chirp HD": 2
        case "Neural2": 3
        case "News": 4
        case "Wavenet": 5
        case "Standard": 7
        default: 6
        }
    }
}

public struct VoiceSelection: Sendable, Equatable {
    public var languageCode: String
    public var name: String
    public var speakingRate: Double
    public var pitch: Double
    public var encoding: TTSAudioEncoding

    public init(languageCode: String, name: String, speakingRate: Double = 1, pitch: Double = 0, encoding: TTSAudioEncoding = .mp3) {
        self.languageCode = languageCode
        self.name = name
        self.speakingRate = speakingRate
        self.pitch = pitch
        self.encoding = encoding
    }

    public init(settings: AppSettings.Voice) {
        self.init(languageCode: settings.languageCode,
                  name: settings.voiceName ?? GoogleCloudTTSService.defaultVoiceName,
                  speakingRate: settings.speakingRate, pitch: settings.pitch, encoding: settings.encoding)
    }

    public var supportsPitch: Bool { !name.contains("Chirp") }
}

public struct SynthesizedAudio: Sendable {
    public let data: Data
    public let encoding: TTSAudioEncoding
    public let latencyMs: Double
    public let characters: Int
}

public enum TTSError: Error, LocalizedError, Equatable, Sendable {
    case missingCredentials
    case invalidCredentials(String)
    case permissionDenied(String)
    case quotaExceeded(String)
    case invalidRequest(String)
    case textTooLong(bytes: Int)
    case server(status: Int, message: String)
    case network(String)
    case cancelled
    case decoding(String)
    case playbackFailed(String)

    public var errorDescription: String? {
        switch self {
        case .missingCredentials: "No Google Cloud TTS API key is configured. Add it in Voice & Speech."
        case .invalidCredentials(let m): "The Google Cloud API key was rejected: \(m)"
        case .permissionDenied(let m): "Google Cloud denied the request. Check that the Text-to-Speech API is enabled and the key is allowed to use it. \(m)"
        case .quotaExceeded(let m): "Google Cloud TTS quota exceeded: \(m)"
        case .invalidRequest(let m): "Google Cloud TTS rejected the request: \(m)"
        case .textTooLong(let bytes): "Text is too long for one synthesis request (\(bytes) bytes; limit 5,000)."
        case .server(let status, let m): "Google Cloud TTS server error \(status): \(m)"
        case .network(let m): "Network error contacting Google Cloud TTS: \(m)"
        case .cancelled: "Speech was cancelled."
        case .decoding(let m): "Could not decode the audio returned by Google: \(m)"
        case .playbackFailed(let m): "Audio playback failed: \(m)"
        }
    }
}
