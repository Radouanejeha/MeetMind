import AVFoundation
import Foundation
import Testing
@testable import MeetMindCore

/// Manual diagnostic: MEETMIND_MIC_DIAG=1 swift test --filter MicDiagnosticTests
@Suite("Mic diagnostic", .enabled(if: ProcessInfo.processInfo.environment["MEETMIND_MIC_DIAG"] == "1"), .serialized)
struct MicDiagnosticTests {
    func measure(echo: Bool) async throws {
        let mic = MicrophoneCapture()
        let stream = try mic.start(echoCancellation: echo)
        let fmt = mic.engine.inputNode.outputFormat(forBus: 0)
        var samples = 0
        var peak: Float = 0
        var sumSq: Double = 0
        let start = Date()
        for await chunk in stream {
            samples += chunk.count
            for s in chunk { peak = max(peak, abs(s)); sumSq += Double(s * s) }
            if Date().timeIntervalSince(start) > 3 { break }
        }
        mic.stop()
        let rms = samples > 0 ? (sumSq / Double(samples)).squareRoot() : 0
        print("MIC echo=\(echo) inputFormat=\(fmt.sampleRate)Hz/\(fmt.channelCount)ch samples=\(samples) (\(String(format: "%.1f", Double(samples) / 16_000))s) peak=\(peak) rms=\(String(format: "%.5f", rms)) device=\(mic.activeDeviceName ?? "?")")
    }

    @Test func withoutEchoCancellation() async throws { try await measure(echo: false) }
    @Test func withEchoCancellation() async throws { try await measure(echo: true) }
}
