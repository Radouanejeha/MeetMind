#if DEBUG
import AVFoundation
import Foundation

/// Debug-only: `open --env MEETMIND_MIC_DIAG=/path/out.txt "MeetMind AI.app"` records 4 s of raw
/// microphone input (with and without voice processing) and writes per-channel levels.
@MainActor
enum MicDiagnostics {
    static func runIfRequested() {
        guard let path = ProcessInfo.processInfo.environment["MEETMIND_MIC_DIAG"], !path.isEmpty else { return }
        Task {
            var report = ""
            for vp in [false, true] {
                let engine = AVAudioEngine()
                let input = engine.inputNode
                if vp { try? input.setVoiceProcessingEnabled(true) }
                let format = input.outputFormat(forBus: 0)
                let channels = Int(format.channelCount)
                let stats = ChannelStats(channels: channels)
                input.installTap(onBus: 0, bufferSize: 4_096, format: format) { buffer, _ in stats.add(buffer) }
                engine.prepare()
                do { try engine.start() } catch { report += "vp=\(vp) start error \(error)\n"; continue }
                try? await Task.sleep(for: .seconds(4))
                input.removeTap(onBus: 0)
                engine.stop()
                report += "vp=\(vp) format=\(format.sampleRate)Hz/\(channels)ch frames=\(stats.frames)\n" + stats.summary() + "\n"
            }
            try? report.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }
}

final class ChannelStats: @unchecked Sendable {
    private let lock = NSLock()
    private var sumSq: [Double]
    private var peak: [Float]
    private(set) var frames = 0

    init(channels: Int) {
        sumSq = Array(repeating: 0, count: channels)
        peak = Array(repeating: 0, count: channels)
    }

    func add(_ buffer: AVAudioPCMBuffer) {
        guard let data = buffer.floatChannelData else { return }
        lock.lock(); defer { lock.unlock() }
        let n = Int(buffer.frameLength)
        frames += n
        for c in 0..<min(sumSq.count, Int(buffer.format.channelCount)) {
            for i in 0..<n {
                let s = data[c][i * buffer.stride]
                sumSq[c] += Double(s * s)
                peak[c] = max(peak[c], abs(s))
            }
        }
    }

    func summary() -> String {
        lock.lock(); defer { lock.unlock() }
        return sumSq.enumerated().map { c, s in
            "  ch\(c): rms=\(String(format: "%.5f", frames > 0 ? (s / Double(frames)).squareRoot() : 0)) peak=\(String(format: "%.4f", peak[c]))"
        }.joined(separator: "\n")
    }
}
#endif
