import Foundation

/// Cleans up helper processes left behind by a previous MeetMind run (e.g. after a crash or a
/// force quit). A leftover helper keeps its port or model memory busy.
public enum StaleProcesses {
    /// Terminates processes whose full command line contains `marker` (an absolute path owned by
    /// MeetMind, e.g. its Whisper model). Returns true if any were found.
    @discardableResult
    public static func terminate(commandContaining marker: String, wait: Duration = .seconds(1)) -> Bool {
        let pattern = NSRegularExpression.escapedPattern(for: marker)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        p.arguments = ["-f", pattern]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        let found = p.terminationStatus == 0
        if found { Thread.sleep(forTimeInterval: Double(wait.components.seconds) + Double(wait.components.attoseconds) / 1e18) }
        return found
    }
}
