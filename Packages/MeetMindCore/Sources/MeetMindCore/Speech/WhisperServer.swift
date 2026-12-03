import Darwin
import Foundation

public struct WhisperTranscription: Sendable, Equatable {
    public struct Segment: Sendable, Equatable {
        public let start: TimeInterval
        public let end: TimeInterval
        public let text: String
        public let noSpeechProbability: Double?
    }

    public let text: String
    public let language: String?
    public let segments: [Segment]
    public let latencyMs: Double
}

public enum WhisperError: Error, LocalizedError, Equatable {
    case executableNotFound
    case modelNotFound(String)
    case startFailed(String)
    case notRunning
    case http(Int, String)
    case decoding(String)

    public var errorDescription: String? {
        switch self {
        case .executableNotFound: "whisper.cpp is not installed. Run: brew install whisper-cpp"
        case .modelNotFound(let path): "Speech model not found at \(path). Download it from Voice & Speech → Speech recognition."
        case .startFailed(let m): "The local speech recognizer could not start: \(m)"
        case .notRunning: "The local speech recognizer is not running."
        case .http(let s, let m): "Speech recognizer error \(s): \(m)"
        case .decoding(let m): "Unexpected speech recognizer response: \(m)"
        }
    }
}

/// Manages a local `whisper-server` (whisper.cpp) child process bound to 127.0.0.1. The model
/// stays loaded between utterances, so each segment is transcribed with low latency on Metal.
public actor WhisperServer {
    public static let modelFileName = "ggml-large-v3-turbo-q5_0.bin"
    public static let modelURL = URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin")!
    public static let modelApproximateBytes: Int64 = 574_000_000

    public struct Configuration: Sendable {
        public var executable: URL
        public var model: URL
        public var threads: Int
        public var logFile: URL?

        public init(executable: URL, model: URL, threads: Int = 6, logFile: URL? = nil) {
            self.executable = executable
            self.model = model
            self.threads = threads
            self.logFile = logFile
        }
    }

    public static func modelPath(in paths: AppPaths) -> URL {
        paths.url(.models).appendingPathComponent("whisper", isDirectory: true).appendingPathComponent(modelFileName)
    }

    public static func configuration(paths: AppPaths) throws -> Configuration {
        guard let exe = DependencyProbe.locate("whisper-server") else { throw WhisperError.executableNotFound }
        let model = modelPath(in: paths)
        guard FileManager.default.fileExists(atPath: model.path) else { throw WhisperError.modelNotFound(model.path) }
        return Configuration(executable: exe, model: model, logFile: paths.url(.logs).appendingPathComponent("whisper-server.log"))
    }

    private let configuration: Configuration
    private let session: URLSession
    private var process: Process?
    private var baseURL: URL?
    private let log = Log("whisper")

    public init(configuration: Configuration, session: URLSession = .shared) {
        self.configuration = configuration
        self.session = session
    }

    public var isRunning: Bool { process?.isRunning == true && baseURL != nil }

    public func start() async throws {
        if isRunning { return }
        if StaleProcesses.terminate(commandContaining: configuration.model.path, wait: .milliseconds(200)) { log.info("stopped a leftover whisper-server") }
        let port = try Self.freePort()
        let p = Process()
        p.executableURL = configuration.executable
        p.arguments = ["-m", configuration.model.path, "--host", "127.0.0.1", "--port", "\(port)",
                       "-t", "\(configuration.threads)", "-l", "en"]
        if let logFile = configuration.logFile {
            FileManager.default.createFile(atPath: logFile.path, contents: nil)
            let handle = try FileHandle(forWritingTo: logFile)
            p.standardOutput = handle
            p.standardError = handle
        } else {
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
        }
        do { try p.run() } catch { throw WhisperError.startFailed(error.localizedDescription) }
        process = p
        let url = URL(string: "http://127.0.0.1:\(port)")!
        let started = ContinuousClock.now
        while started.duration(to: .now) < .seconds(90) {
            guard p.isRunning else { process = nil; throw WhisperError.startFailed("process exited (see logs/whisper-server.log)") }
            var request = URLRequest(url: url, timeoutInterval: 1)
            request.httpMethod = "GET"
            if let (_, response) = try? await session.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200 {
                baseURL = url
                log.info("whisper-server ready on port \(port) in \(started.duration(to: .now))")
                return
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        p.terminate()
        process = nil
        throw WhisperError.startFailed("timed out loading the model")
    }

    public func stop() {
        process?.terminate()
        process = nil
        baseURL = nil
        log.info("whisper-server stopped")
    }

    /// Transcribes 16 kHz mono samples.
    public func transcribe(samples: [Float], language: String = "en", prompt: String? = nil) async throws -> WhisperTranscription {
        try await transcribe(wav: WAVEncoder.encode(samples), language: language, prompt: prompt)
    }

    /// - Parameter prompt: initial prompt that biases spelling (e.g. the agent's name).
    public func transcribe(wav: Data, language: String = "en", prompt: String? = nil) async throws -> WhisperTranscription {
        guard let baseURL, process?.isRunning == true else { throw WhisperError.notRunning }
        let boundary = "MeetMind-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"segment.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(wav)
        body.append(Data("\r\n".utf8))
        field("response_format", "verbose_json")
        field("temperature", "0.0")
        field("language", language)
        if let prompt, !prompt.isEmpty { field("prompt", prompt) }
        body.append(Data("--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: baseURL.appendingPathComponent("inference"), timeoutInterval: 120)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let start = ContinuousClock.now
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw WhisperError.http(status, String(decoding: data.prefix(300), as: UTF8.self)) }
        let d = start.duration(to: .now)
        return try Self.parse(data, latencyMs: Double(d.components.seconds) * 1_000 + Double(d.components.attoseconds) / 1e15)
    }

    static func parse(_ data: Data, latencyMs: Double) throws -> WhisperTranscription {
        struct Response: Decodable {
            struct Seg: Decodable {
                var start: Double?
                var end: Double?
                var text: String?
                var no_speech_prob: Double?
            }
            var text: String?
            var language: String?
            var segments: [Seg]?
            var error: String?
        }
        let r: Response
        do { r = try JSONDecoder().decode(Response.self, from: data) } catch { throw WhisperError.decoding(String(describing: error)) }
        if let error = r.error { throw WhisperError.http(200, error) }
        let segments = (r.segments ?? []).map {
            WhisperTranscription.Segment(start: $0.start ?? 0, end: $0.end ?? 0,
                                         text: ($0.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                                         noSpeechProbability: $0.no_speech_prob)
        }
        return WhisperTranscription(text: TranscriptCleaner.clean(r.text ?? segments.map(\.text).joined(separator: " ")),
                                    language: r.language, segments: segments, latencyMs: latencyMs)
    }

    /// Finds a free TCP port on the loopback interface.
    static func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw WhisperError.startFailed("socket() failed") }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) == 0 && getsockname(fd, $0, &len) == 0 }
        }
        guard bound else { throw WhisperError.startFailed("no free port") }
        return Int(UInt16(bigEndian: addr.sin_port))
    }
}

/// Removes whisper artefacts (non-speech tags, silence hallucinations).
public enum TranscriptCleaner {
    static let hallucinations: Set<String> = [
        "thank you.", "thanks for watching!", "thank you for watching.", "you", "bye.", "thank you so much.",
        "please subscribe.", ".", "so", "okay.", "the end.",
    ]

    public static func clean(_ text: String) -> String {
        let stripped = text
            .replacingOccurrences(of: #"\[[^\]]*\]|\([^)]*(music|silence|blank|inaudible|applause|laugh)[^)]*\)|\*[^*]*\*"#,
                                  with: " ", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return hallucinations.contains(stripped.lowercased()) ? "" : stripped
    }
}
