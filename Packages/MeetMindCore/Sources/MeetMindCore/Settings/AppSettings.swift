import Foundation

public struct AppSettings: Codable, Sendable, Equatable {
    public struct Ollama: Codable, Sendable, Equatable {
        public var endpoint = "http://127.0.0.1:11434"
        /// Idle timeout for inference requests (time without any streamed byte).
        public var requestTimeoutSeconds: Double = 300
        public var keepAliveMinutes = 10
        public var enableThinking = false
        public var temperature = 0.3
        /// Context window requested from Ollama (`num_ctx`). Larger values cost memory.
        public var contextTokens = 16_384
        public init() {}
    }

    public struct ModelRoles: Codable, Sendable, Equatable {
        public var reasoningModel: String?
        public var visionModel: String?
        public var embeddingModel: String?
        public init() {}
    }

    public struct Privacy: Codable, Sendable, Equatable {
        /// When on, nothing leaves the Mac (no cloud TTS, no web research).
        public var localOnlyMode = false
        public var webResearchEnabled = false
        public init() {}
    }

    public struct Retention: Codable, Sendable, Equatable {
        public var meetingRetentionDays = 365
        public var transcriptRetentionDays = 90
        public var logRetentionDays = 30
        /// Shared-screen screenshots are deleted after this many days (0 = never stored). Summaries are kept.
        public var screenshotRetentionDays = 7
        public init() {}
    }

    public struct Logging: Codable, Sendable, Equatable {
        public var level: LogLevel = .info
        public init() {}
    }

    public struct Voice: Codable, Sendable, Equatable {
        public var mode: SpeechOutputMode = .googleCloud
        /// When Google Cloud TTS is unavailable, speak with the local macOS voice instead of staying silent.
        public var fallbackToLocal = true
        public var languageCode = "en-US"
        public var voiceName: String? = "en-US-Studio-Q"
        public var speakingRate = 1.0
        public var pitch = 0.0
        public var encoding: TTSAudioEncoding = .mp3
        public var volume = 1.0
        /// Speak the assistant's completed answers aloud in the Live AI Agent.
        public var speakAssistantReplies = false
        public init() {}
    }

    public var ollama = Ollama()
    public var models = ModelRoles()
    public var voice = Voice()
    public var listening = ListeningSettings()
    public var meetingLinks = MeetingLinks()
    public var activation = Activation()
    public var shortcuts = Shortcuts()

    /// One-action activation defaults (remembered so each meeting needs no setup).
    public struct Activation: Codable, Sendable, Equatable {
        /// Join as the visible guest "MeetMind AI (AI Assistant)" when the virtual cable is installed.
        public var joinAsGuest = false
        /// Guest mode: also play MeetMind's voice on this Mac (you hear it even if the guest is not in the call yet).
        public var alsoPlayOnThisMac = false
        /// The user confirms once that they always announce MeetMind; otherwise each activation asks.
        public var consentAnnouncedByDefault = false
        public var watchScreen = true
        public var captureMicrophone = true
        public var useCalendar = true
        public init() {}
    }

    /// Global keyboard shortcuts (key: a letter, a digit or "Space").
    public struct Shortcuts: Codable, Sendable, Equatable {
        public struct Shortcut: Codable, Sendable, Equatable {
            public var key: String
            public var command = true
            public var option = true
            public var control = false
            public var shift = false
            public init(key: String) { self.key = key }
            public var display: String { (control ? "⌃" : "") + (option ? "⌥" : "") + (shift ? "⇧" : "") + (command ? "⌘" : "") + (key == "Space" ? "Space" : key.uppercased()) }
        }
        public var activate = Shortcut(key: "M")
        public var ask = Shortcut(key: "Space")
        public var toggleSilent = Shortcut(key: "S")
        public var stopSpeech = Shortcut(key: "X")
        public init() {}
    }

    /// Teams meeting links saved on this Mac (local database only).
    public struct MeetingLinks: Codable, Sendable, Equatable {
        public struct Saved: Codable, Sendable, Equatable, Identifiable, Hashable {
            public var id = UUID()
            public var name: String
            public var url: String
            public var savedAt = Date()
            public init(name: String, url: String) {
                self.name = name
                self.url = url
            }
        }
        /// The link last entered on the Meetings screen (restored automatically).
        public var lastLink = ""
        public var saved: [Saved] = []
        public init() {}
    }
    public var privacy = Privacy()
    public var retention = Retention()
    public var logging = Logging()
    public var onboardingCompleted = false
    /// The agent's instructions (system prompt). nil/empty = default. Safety rules are always added.
    public var agentInstructions: String?

    public init() {}

    public var ollamaURL: URL? {
        guard let url = URL(string: ollama.endpoint),
              let scheme = url.scheme, ["http", "https"].contains(scheme), url.host != nil else { return nil }
        return url
    }

    /// Validation messages for the settings form; empty when valid.
    public func validationErrors() -> [String] {
        var errors: [String] = []
        if ollamaURL == nil { errors.append("Ollama endpoint must be an http(s) URL.") }
        if ollama.requestTimeoutSeconds < 10 { errors.append("Inference timeout must be at least 10 seconds.") }
        if !(1_024...262_144).contains(ollama.contextTokens) { errors.append("Context window must be 1,024–262,144 tokens.") }
        if !(0...2).contains(ollama.temperature) { errors.append("Temperature must be between 0 and 2.") }
        if !(0.25...4).contains(voice.speakingRate) { errors.append("Speaking rate must be between 0.25 and 4.") }
        if !(300...3_000).contains(listening.endOfTurnSilenceMs) { errors.append("End-of-turn silence must be 300–3000 ms.") }
        if !(-20...20).contains(voice.pitch) { errors.append("Pitch must be between -20 and 20 semitones.") }
        if retention.transcriptRetentionDays < 1 || retention.meetingRetentionDays < 1 {
            errors.append("Retention periods must be at least 1 day.")
        }
        return errors
    }
}

enum SettingsCoding {
    /// Decodes `data` over `defaults`, so keys added in newer versions fall back to defaults
    /// instead of failing the whole decode.
    static func decode<T: Codable>(_ data: Data, defaults: T) throws -> T {
        let base = try JSONSerialization.jsonObject(with: JSONEncoder().encode(defaults))
        let stored = try JSONSerialization.jsonObject(with: data)
        let merged = merge(base, stored)
        return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: merged))
    }

    private static func merge(_ base: Any, _ override: Any) -> Any {
        guard var baseDict = base as? [String: Any], let overrideDict = override as? [String: Any] else {
            return override
        }
        for (key, value) in overrideDict {
            baseDict[key] = baseDict[key].map { merge($0, value) } ?? value
        }
        return baseDict
    }
}
