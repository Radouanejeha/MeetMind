import Foundation
import os
import Synchronization

public enum LogLevel: Int, Sendable, Codable, CaseIterable, Comparable {
    case debug = 0, info, notice, warning, error

    public var label: String {
        switch self {
        case .debug: "DEBUG"
        case .info: "INFO"
        case .notice: "NOTICE"
        case .warning: "WARN"
        case .error: "ERROR"
        }
    }

    public static func < (lhs: LogLevel, rhs: LogLevel) -> Bool { lhs.rawValue < rhs.rawValue }

    var osType: OSLogType {
        switch self {
        case .debug: .debug
        case .info: .info
        case .notice: .default
        case .warning: .error
        case .error: .fault
        }
    }
}

/// Append-only rotating log file. All I/O happens on a private serial queue.
public final class FileLogWriter: @unchecked Sendable {
    public let directory: URL
    private let maxBytes: UInt64
    private let maxFiles: Int
    private let queue = DispatchQueue(label: "ai.meetmind.filelog")
    private var handle: FileHandle?

    public init(directory: URL, maxBytes: UInt64 = 5_000_000, maxFiles: Int = 3) {
        self.directory = directory
        self.maxBytes = maxBytes
        self.maxFiles = maxFiles
    }

    public var currentLogURL: URL { directory.appendingPathComponent("meetmind.log") }

    public func write(_ line: String) {
        queue.async { [self] in
            rotateIfNeeded()
            if handle == nil { openHandle() }
            handle?.write(Data((line + "\n").utf8))
        }
    }

    /// Blocks until queued writes are flushed.
    public func flush() {
        queue.sync { try? handle?.synchronize() }
    }

    public func tail(maxLines: Int) -> [String] {
        queue.sync {
            guard let data = try? Data(contentsOf: currentLogURL),
                  let text = String(data: data, encoding: .utf8) else { return [] }
            return Array(text.split(separator: "\n", omittingEmptySubsequences: true).suffix(maxLines).map(String.init))
        }
    }

    private func openHandle() {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: currentLogURL.path) {
            fm.createFile(atPath: currentLogURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        handle = try? FileHandle(forWritingTo: currentLogURL)
        _ = try? handle?.seekToEnd()
    }

    private func rotateIfNeeded() {
        let fm = FileManager.default
        guard let size = (try? fm.attributesOfItem(atPath: currentLogURL.path)[.size]) as? UInt64,
              size >= maxBytes else { return }
        try? handle?.close()
        handle = nil
        for index in stride(from: maxFiles - 1, through: 1, by: -1) {
            let src = index == 1 ? currentLogURL : directory.appendingPathComponent("meetmind.\(index - 1).log")
            let dst = directory.appendingPathComponent("meetmind.\(index).log")
            try? fm.removeItem(at: dst)
            try? fm.moveItem(at: src, to: dst)
        }
    }
}

/// Global logging configuration.
public enum LogSystem {
    private struct State: Sendable {
        var writer: FileLogWriter?
        var minimumLevel: LogLevel = .info
    }

    private static let state = Mutex(State())

    public static func configure(directory: URL, level: LogLevel) {
        state.withLock {
            $0.writer = FileLogWriter(directory: directory)
            $0.minimumLevel = level
        }
    }

    public static func setLevel(_ level: LogLevel) {
        state.withLock { $0.minimumLevel = level }
    }

    public static var minimumLevel: LogLevel { state.withLock { $0.minimumLevel } }
    public static var writer: FileLogWriter? { state.withLock { $0.writer } }
}

/// Category logger. Every message is redacted before it reaches os_log or the file.
public struct Log: Sendable {
    public let category: String
    private let logger: Logger

    public init(_ category: String) {
        self.category = category
        self.logger = Logger(subsystem: "ai.meetmind.MeetMindAI", category: category)
    }

    public func debug(_ message: @autoclosure () -> String) { emit(.debug, message()) }
    public func info(_ message: @autoclosure () -> String) { emit(.info, message()) }
    public func notice(_ message: @autoclosure () -> String) { emit(.notice, message()) }
    public func warning(_ message: @autoclosure () -> String) { emit(.warning, message()) }
    public func error(_ message: @autoclosure () -> String) { emit(.error, message()) }

    private func emit(_ level: LogLevel, _ message: String) {
        guard level >= LogSystem.minimumLevel else { return }
        let safe = Redactor.redact(message)
        logger.log(level: level.osType, "\(safe, privacy: .public)")
        LogSystem.writer?.write("\(Date().formatted(.iso8601)) [\(level.label)] [\(category)] \(safe)")
    }
}
