import Foundation

public protocol SpeechSynthesizing: Sendable {
    func synthesize(_ text: String, voice: VoiceSelection) async throws -> SynthesizedAudio
}

/// Google Cloud Text-to-Speech REST client (https://cloud.google.com/text-to-speech/docs/reference/rest).
/// Only the text to be spoken is sent. The API key goes in the `X-Goog-Api-Key` header and never
/// in the URL or the logs.
public struct GoogleCloudTTSService: SpeechSynthesizing, CustomStringConvertible {
    public static let defaultBaseURL = URL(string: "https://texttospeech.googleapis.com/v1/")!
    public static let defaultVoiceName = "en-US-Studio-Q"
    public static let maxInputBytes = 5_000
    /// MeetMind's voice output is English only (US and UK).
    public static let supportedLanguages: [(code: String, name: String)] = [("en-US", "English (US)"), ("en-GB", "English (UK)")]

    private let apiKey: String
    private let baseURL: URL
    private let session: URLSession
    private let timeout: TimeInterval
    private let log = Log("tts")

    public init(apiKey: String, baseURL: URL = GoogleCloudTTSService.defaultBaseURL,
                session: URLSession = .shared, timeout: TimeInterval = 20) {
        self.apiKey = apiKey
        self.baseURL = baseURL
        self.session = session
        self.timeout = timeout
    }

    public var description: String { "GoogleCloudTTSService(key: \(Redactor.mask(apiKey)))" }

    // MARK: - Voices

    /// Voices for `languageCode`, excluding Gemini-based voices, best quality first.
    public func listVoices(languageCode: String) async throws -> [TTSVoice] {
        struct Response: Decodable { var voices: [TTSVoice]? }
        var components = URLComponents(url: baseURL.appendingPathComponent("voices"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "languageCode", value: languageCode)]
        let data = try await send(URLRequest(url: components.url!), operation: "voices")
        let voices = try decode(Response.self, data).voices ?? []
        return voices
            .filter { !$0.isGeminiVoice && $0.languageCodes.contains(languageCode) }
            .sorted { ($0.qualityRank, $0.name) < ($1.qualityRank, $1.name) }
    }

    /// Verifies credentials and API access; returns the number of usable English (US) voices.
    public func testConnection() async throws -> Int {
        try await listVoices(languageCode: "en-US").count
    }

    // MARK: - Synthesis

    public func synthesize(_ text: String, voice: VoiceSelection) async throws -> SynthesizedAudio {
        let bytes = text.utf8.count
        guard bytes <= Self.maxInputBytes else { throw TTSError.textTooLong(bytes: bytes) }
        let body = Self.requestBody(text: text, voice: voice)
        var request = URLRequest(url: baseURL.appendingPathComponent("text:synthesize"))
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let start = ContinuousClock.now
        let data = try await send(request, operation: "synthesize")
        let elapsed = start.duration(to: .now)
        let latency = Double(elapsed.components.seconds) * 1_000 + Double(elapsed.components.attoseconds) / 1e15

        struct Response: Decodable { var audioContent: String }
        let response = try decode(Response.self, data)
        guard let audio = Data(base64Encoded: response.audioContent), !audio.isEmpty else {
            throw TTSError.decoding("audioContent is not valid Base64")
        }
        log.info("synthesized chars=\(text.count) voice=\(voice.name) encoding=\(voice.encoding.rawValue) bytes=\(audio.count) latency=\(Int(latency))ms")
        return SynthesizedAudio(data: audio, encoding: voice.encoding, latencyMs: latency, characters: text.count)
    }

    static func requestBody(text: String, voice: VoiceSelection) -> [String: Any] {
        var audioConfig: [String: Any] = ["audioEncoding": voice.encoding.rawValue, "speakingRate": voice.speakingRate]
        if voice.supportsPitch, voice.pitch != 0 { audioConfig["pitch"] = voice.pitch }
        return ["input": ["text": text],
                "voice": ["languageCode": voice.languageCode, "name": voice.name],
                "audioConfig": audioConfig]
    }

    // MARK: - Transport

    private func send(_ request: URLRequest, operation: String) async throws -> Data {
        var request = request
        request.timeoutInterval = timeout
        request.setValue(apiKey, forHTTPHeaderField: "X-Goog-Api-Key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw TTSError.network("non-HTTP response") }
            guard (200..<300).contains(http.statusCode) else {
                let error = Self.mapError(status: http.statusCode, body: data)
                log.warning("\(operation) failed status=\(http.statusCode): \(error.localizedDescription)")
                throw error
            }
            return data
        } catch let error as TTSError {
            throw error
        } catch is CancellationError {
            throw TTSError.cancelled
        } catch let error as URLError {
            if error.code == .cancelled { throw TTSError.cancelled }
            throw TTSError.network(error.localizedDescription)
        }
    }

    static func mapError(status: Int, body: Data) -> TTSError {
        struct Envelope: Decodable {
            struct Detail: Decodable { var reason: String? }
            struct Body: Decodable { var message: String?; var status: String?; var details: [Detail]? }
            var error: Body?
        }
        let envelope = try? JSONDecoder().decode(Envelope.self, from: body)
        let message = Redactor.redact(envelope?.error?.message ?? String(decoding: body.prefix(300), as: UTF8.self))
        let reasons = envelope?.error?.details?.compactMap(\.reason) ?? []
        switch status {
        case 400 where reasons.contains("API_KEY_INVALID") || message.localizedCaseInsensitiveContains("API key not valid"):
            return .invalidCredentials(message)
        case 401: return .invalidCredentials(message)
        case 403: return .permissionDenied(message)
        case 429: return .quotaExceeded(message)
        case 400..<500: return .invalidRequest(message)
        default: return .server(status: status, message: message)
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) } catch { throw TTSError.decoding(String(describing: error)) }
    }
}
