import Foundation

public enum AnalyticsError: Error, LocalizedError, Equatable {
    case runtimeMissing(String)
    case startFailed(String)
    case operation(String)
    case timeout(String)

    public var errorDescription: String? {
        switch self {
        case .runtimeMissing(let m): "The analytics runtime is not set up: \(m)"
        case .startFailed(let m): "The analytics worker could not start: \(m)"
        case .operation(let m): "Analysis failed: \(m)"
        case .timeout(let op): "The analysis “\(op)” timed out."
        }
    }
}

/// Runs the local Python analytics worker (pandas/NumPy/SciPy/statsmodels/Plotly) as a child
/// process and exchanges line-delimited JSON. All numbers shown by MeetMind come from here.
public actor AnalyticsEngine {
    public static let workerFileName = "meetmind_worker.py"

    public static func venvPython(paths: AppPaths) -> URL {
        paths.root.appendingPathComponent("python/venv/bin/python")
    }

    public static func make(paths: AppPaths, workerScript: URL) throws -> AnalyticsEngine {
        let python = venvPython(paths: paths)
        guard FileManager.default.isExecutableFile(atPath: python.path) else {
            throw AnalyticsError.runtimeMissing("Python environment not found at \(python.path)")
        }
        guard FileManager.default.fileExists(atPath: workerScript.path) else {
            throw AnalyticsError.runtimeMissing("worker script missing")
        }
        return AnalyticsEngine(python: python, script: workerScript, logFile: paths.url(.logs).appendingPathComponent("analytics.log"))
    }

    private let python: URL
    private let script: URL
    private let logFile: URL?
    private var process: Process?
    private var input: FileHandle?
    private var pending: [String: CheckedContinuation<JSONValue, Error>] = [:]
    private var readerTask: Task<Void, Never>?
    private var ready: CheckedContinuation<Void, Error>?
    private let log = Log("analytics")

    public init(python: URL, script: URL, logFile: URL? = nil) {
        self.python = python
        self.script = script
        self.logFile = logFile
    }

    public var isRunning: Bool { process?.isRunning == true }

    public func start() async throws {
        if isRunning { return }
        let p = Process()
        p.executableURL = python
        p.arguments = ["-I", "-u", script.path] // isolated mode: no user site-packages, no CWD imports
        let stdin = Pipe(), stdout = Pipe()
        p.standardInput = stdin
        p.standardOutput = stdout
        if let logFile {
            FileManager.default.createFile(atPath: logFile.path, contents: nil)
            p.standardError = try FileHandle(forWritingTo: logFile)
        } else {
            p.standardError = FileHandle.nullDevice
        }
        do { try p.run() } catch { throw AnalyticsError.startFailed(error.localizedDescription) }
        process = p
        input = stdin.fileHandleForWriting
        let lines = stdout.fileHandleForReading.bytes.lines
        readerTask = Task { [weak self] in
            do {
                for try await line in lines { await self?.receive(line) }
            } catch {}
            await self?.workerExited()
        }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in ready = c }
        log.info("analytics worker ready")
    }

    public func stop() {
        input?.closeFile()
        process?.terminate()
        process = nil
        readerTask?.cancel()
    }

    /// Runs one operation. `params` must be JSON-serialisable.
    public func call(_ op: String, _ params: JSONValue, timeout: Duration = .seconds(180)) async throws -> JSONValue {
        if !isRunning { try await start() }
        let id = UUID().uuidString
        let request: JSONValue = ["id": .string(id), "op": .string(op), "params": params]
        let data = try request.encoded() + Data("\n".utf8)
        let started = ContinuousClock.now
        let result = try await withCheckedThrowingContinuation { (c: CheckedContinuation<JSONValue, Error>) in
            pending[id] = c
            do { try input?.write(contentsOf: data) } catch {
                pending.removeValue(forKey: id)?.resume(throwing: AnalyticsError.startFailed(error.localizedDescription))
                return
            }
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.expire(id, op: op)
            }
        }
        log.info("op=\(op) took \(started.duration(to: .now))")
        return result
    }

    private func expire(_ id: String, op: String) {
        pending.removeValue(forKey: id)?.resume(throwing: AnalyticsError.timeout(op))
    }

    private func receive(_ line: String) {
        guard let value = try? JSONValue.decode(Data(line.utf8)) else { return }
        if value["ready"].boolValue == true {
            ready?.resume()
            ready = nil
            return
        }
        guard let id = value["id"].stringValue, let c = pending.removeValue(forKey: id) else { return }
        if value["ok"].boolValue == true {
            c.resume(returning: value["result"])
        } else {
            c.resume(throwing: AnalyticsError.operation(value["error"].stringValue ?? "unknown error"))
        }
    }

    private func workerExited() {
        ready?.resume(throwing: AnalyticsError.startFailed("worker exited (see logs/analytics.log)"))
        ready = nil
        for (_, c) in pending { c.resume(throwing: AnalyticsError.startFailed("worker exited")) }
        pending = [:]
        process = nil
    }
}
