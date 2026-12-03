import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit

/// Converts any PCM buffer to 16 kHz mono Float32. Used serially from a single audio thread.
final class AudioResampler: @unchecked Sendable {
    static let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?

    func convert(_ input: AVAudioPCMBuffer) -> [Float] {
        // Voice processing on macOS delivers 9 channels (Mac mic arrays deliver 3+), with the
        // processed voice on channel 0. Averaging every channel would dilute speech ~9× (−19 dB)
        // and hide it from voice detection, so multi-channel input uses channel 0 only.
        let buffer = input.format.channelCount > 2 ? (Self.firstChannel(of: input) ?? input) : input
        if inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: Self.targetFormat)
            converter?.downmix = true
            inputFormat = buffer.format
        }
        guard let converter, buffer.frameLength > 0 else { return [] }
        let ratio = Self.targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 256)
        guard let output = AVAudioPCMBuffer(pcmFormat: Self.targetFormat, frameCapacity: capacity) else { return [] }
        nonisolated(unsafe) var provided = false
        nonisolated(unsafe) let input = buffer
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if provided {
                status.pointee = .noDataNow
                return nil
            }
            provided = true
            status.pointee = .haveData
            return input
        }
        guard error == nil, let channel = output.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: channel[0], count: Int(output.frameLength)))
    }

    static func firstChannel(of buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let source = buffer.floatChannelData,
              let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: buffer.format.sampleRate, channels: 1, interleaved: false),
              let out = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buffer.frameLength),
              let dest = out.floatChannelData else { return nil }
        out.frameLength = buffer.frameLength
        let stride = buffer.stride
        for i in 0..<Int(buffer.frameLength) { dest[0][i] = source[0][i * stride] }
        return out
    }
}

public enum AudioPermission {
    public static func requestMicrophone() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    public static let screenRecordingSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
    public static let microphoneSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
}

public enum CaptureError: Error, LocalizedError {
    case microphoneDenied
    case screenRecordingDenied(String)
    case noDisplay
    case appNotRunning(String)

    public var errorDescription: String? {
        switch self {
        case .microphoneDenied: "Microphone access is off for MeetMind AI. Enable it in System Settings → Privacy & Security → Microphone."
        case .screenRecordingDenied(let m): "MeetMind AI needs Screen & System Audio Recording permission to hear the meeting (System Settings → Privacy & Security). \(m)"
        case .noDisplay: "No display is available for audio capture."
        case .appNotRunning(let app): "\(app) is not running."
        }
    }
}

/// Local microphone capture with Apple voice processing (echo cancellation), so the agent's own
/// voice coming out of the speakers is not transcribed as the user.
public final class MicrophoneCapture: @unchecked Sendable {
    public let engine = AVAudioEngine()
    private let resampler = AudioResampler()
    private var continuation: AsyncStream<[Float]>.Continuation?

    public init() {}

    /// The device actually used (after applying the preference).
    public private(set) var activeDeviceName: String?

    public func start(echoCancellation: Bool = true, deviceUID: String? = nil) throws -> AsyncStream<[Float]> {
        let input = engine.inputNode
        if echoCancellation {
            try? input.setVoiceProcessingEnabled(true)
            // Voice processing normally ducks other apps' audio (Teams would become quiet). Keep
            // other audio at full volume; echo cancellation still works.
            input.voiceProcessingOtherAudioDuckingConfiguration =
                AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
        }
        if let deviceUID, var deviceID = AudioDevices.deviceID(forUID: deviceUID), let unit = input.audioUnit {
            let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                              &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size))
            if status != noErr { Log("capture").warning("could not select input device (status \(status)); using default") }
        }
        activeDeviceName = AudioDevices.inputDevices().first { $0.id == deviceUID }?.name
            ?? AudioDevices.inputDevices().first(where: \.isDefault)?.name
        let format = input.outputFormat(forBus: 0)
        let (stream, continuation) = AsyncStream<[Float]>.makeStream(bufferingPolicy: .bufferingNewest(400))
        let resampler = self.resampler
        input.installTap(onBus: 0, bufferSize: 4_096, format: format) { buffer, _ in
            let samples = resampler.convert(buffer)
            if !samples.isEmpty { continuation.yield(samples) }
        }
        engine.prepare()
        try engine.start()
        self.continuation = continuation
        return stream
    }

    public func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        continuation?.finish()
        continuation = nil
    }
}

public struct CapturableApp: Sendable, Hashable, Identifiable {
    public let bundleIdentifier: String
    public let name: String
    public var id: String { bundleIdentifier }
}

/// Captures computer audio with ScreenCaptureKit, either from one app (e.g. Teams or the browser
/// running Teams) or from everything except MeetMind itself.
public final class SystemAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public static let preferredMeetingApps = ["com.microsoft.teams2", "com.microsoft.teams", "com.microsoft.edgemac",
                                              "com.google.Chrome", "com.apple.Safari", "company.thebrowser.Browser",
                                              "org.mozilla.firefox", "us.zoom.xos"]

    private var stream: SCStream?
    private let resampler = AudioResampler()
    private var continuation: AsyncStream<[Float]>.Continuation?
    private let queue = DispatchQueue(label: "ai.meetmind.capture.system-audio")

    public override init() { super.init() }

    public static func runningApps() async throws -> [CapturableApp] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let own = Bundle.main.bundleIdentifier
        let apps = content.applications
            .filter { !$0.bundleIdentifier.isEmpty && $0.bundleIdentifier != own && !$0.applicationName.isEmpty }
            .map { CapturableApp(bundleIdentifier: $0.bundleIdentifier, name: $0.applicationName) }
        let unique = Dictionary(apps.map { ($0.bundleIdentifier, $0) }, uniquingKeysWith: { a, _ in a }).values
        return unique.sorted { a, b in
            let ia = preferredMeetingApps.firstIndex(of: a.bundleIdentifier) ?? .max
            let ib = preferredMeetingApps.firstIndex(of: b.bundleIdentifier) ?? .max
            return ia != ib ? ia < ib : a.name < b.name
        }
    }

    /// - Parameter appBundleID: capture only this app; `nil` captures all audio except MeetMind's.
    public func start(appBundleID: String?) async throws -> AsyncStream<[Float]> {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            throw CaptureError.screenRecordingDenied(error.localizedDescription)
        }
        guard let display = content.displays.first else { throw CaptureError.noDisplay }
        let filter: SCContentFilter
        if let appBundleID {
            guard let app = content.applications.first(where: { $0.bundleIdentifier == appBundleID }) else {
                throw CaptureError.appNotRunning(appBundleID)
            }
            filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
        } else {
            let own = content.applications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
            filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
        }
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.queueDepth = 3

        let (output, continuation) = AsyncStream<[Float]>.makeStream(bufferingPolicy: .bufferingNewest(400))
        self.continuation = continuation
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        do {
            try await stream.startCapture()
        } catch {
            throw CaptureError.screenRecordingDenied(error.localizedDescription)
        }
        self.stream = stream
        return output
    }

    public func stop() async {
        try? await stream?.stopCapture()
        stream = nil
        continuation?.finish()
        continuation = nil
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid, let buffer = Self.pcmBuffer(from: sampleBuffer) else { return }
        let samples = resampler.convert(buffer)
        if !samples.isEmpty { continuation?.yield(samples) }
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        Log("capture").warning("system audio capture stopped: \(error.localizedDescription)")
        continuation?.finish()
    }

    static func pcmBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let description = sampleBuffer.formatDescription,
              var asbd = description.audioStreamBasicDescription,
              let format = AVAudioFormat(streamDescription: &asbd) else { return nil }
        let frames = AVAudioFrameCount(sampleBuffer.numSamples)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buffer.frameLength = frames
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0, frameCount: Int32(frames),
                                                                  into: buffer.mutableAudioBufferList)
        return status == noErr ? buffer : nil
    }
}

/// Reads an audio file (m4a, mp3, wav, aiff, caf…) as 16 kHz mono samples.
public enum AudioFileReader {
    public static func readSamples(from url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let resampler = AudioResampler()
        var samples: [Float] = []
        samples.reserveCapacity(Int(Double(file.length) / file.processingFormat.sampleRate * 16_000))
        let chunk: AVAudioFrameCount = 65_536
        while file.framePosition < file.length {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk) else { break }
            try file.read(into: buffer, frameCount: chunk)
            if buffer.frameLength == 0 { break }
            samples.append(contentsOf: resampler.convert(buffer))
        }
        return samples
    }
}
