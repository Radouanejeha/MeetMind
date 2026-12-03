import AVFoundation
import CoreAudio
import Foundation

public struct AudioInputDevice: Sendable, Identifiable, Hashable {
    /// Core Audio device UID (stable across reboots).
    public let id: String
    public let name: String
    public let transport: String
    public let isDefault: Bool

    public var symbol: String {
        switch transport {
        case "Bluetooth": "headphones"
        case "USB": "cable.connector"
        case "Built-in": "laptopcomputer"
        default: "mic"
        }
    }
}

public enum MicrophoneModeInfo: String, Sendable {
    case standard = "Standard"
    case voiceIsolation = "Voice Isolation"
    case wideSpectrum = "Wide Spectrum"
}

/// Enumerates Core Audio input devices (microphones, headsets) and exposes Apple's
/// Voice Isolation microphone mode (neural noise suppression, user-controlled).
public enum AudioDevices {
    public static func inputDevices() -> [AudioInputDevice] {
        let defaultID = defaultInputDeviceID()
        return allDeviceIDs().compactMap { id -> AudioInputDevice? in
            guard channelCount(id, scope: kAudioDevicePropertyScopeInput) > 0, let uid = string(id, kAudioDevicePropertyDeviceUID),
                  let name = string(id, kAudioObjectPropertyName) else { return nil }
            return AudioInputDevice(id: uid, name: name, transport: transport(id), isDefault: id == defaultID)
        }
        .sorted { ($0.isDefault ? 0 : 1, $0.name) < ($1.isDefault ? 0 : 1, $1.name) }
    }

    /// Output devices (speakers, headsets, virtual cables such as BlackHole).
    public static func outputDevices() -> [AudioInputDevice] {
        allDeviceIDs().compactMap { id -> AudioInputDevice? in
            guard channelCount(id, scope: kAudioDevicePropertyScopeOutput) > 0, let uid = string(id, kAudioDevicePropertyDeviceUID),
                  let name = string(id, kAudioObjectPropertyName) else { return nil }
            return AudioInputDevice(id: uid, name: name, transport: transport(id), isDefault: false)
        }
        .sorted { $0.name < $1.name }
    }

    static let cableNames = ["blackhole", "loopback", "vb-cable", "soundflower"]

    static func cables() -> [AudioInputDevice] {
        outputDevices().filter { d in cableNames.contains { d.name.lowercased().contains($0) } }
    }

    /// The virtual cable that carries MeetMind's voice into the call (guest's microphone).
    /// Prefers "BlackHole 2ch".
    public static func virtualCable() -> AudioInputDevice? {
        let all = cables()
        return all.first { $0.name.lowercased().contains("2ch") } ?? all.first { !$0.name.lowercased().contains("16ch") } ?? all.first
    }

    /// A second cable that carries the call audio back to MeetMind (guest's speaker). Teams never
    /// returns a participant's own voice, so this stream contains everyone except MeetMind.
    /// Prefers "BlackHole 16ch"; must differ from `virtualCable()`.
    public static func listeningCable() -> AudioInputDevice? {
        guard let voice = virtualCable() else { return nil }
        let rest = cables().filter { $0.id != voice.id }
        guard let output = rest.first(where: { $0.name.lowercased().contains("16ch") }) ?? rest.first else { return nil }
        return inputDevices().first { $0.id == output.id } ?? output
    }

    public static func deviceID(forUID uid: String) -> AudioDeviceID? {
        allDeviceIDs().first { string($0, kAudioDevicePropertyDeviceUID) == uid }
    }

    public static var activeMicrophoneMode: MicrophoneModeInfo {
        switch AVCaptureDevice.activeMicrophoneMode {
        case .voiceIsolation: .voiceIsolation
        case .wideSpectrum: .wideSpectrum
        default: .standard
        }
    }

    /// Opens the system Mic Mode picker (Voice Isolation). macOS only offers it while an app is
    /// actively using the microphone.
    @MainActor
    public static func showMicrophoneModePicker() {
        AVCaptureDevice.showSystemUserInterface(.microphoneModes)
    }

    // MARK: Core Audio helpers

    private static func address(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func allDeviceIDs() -> [AudioDeviceID] {
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func defaultInputDeviceID() -> AudioDeviceID? {
        var addr = address(kAudioHardwarePropertyDefaultInputDevice)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr ? id : nil
    }

    private static func channelCount(_ id: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func transport(_ id: AudioDeviceID) -> String {
        var addr = address(kAudioDevicePropertyTransportType)
        var type: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &type) == noErr else { return "Other" }
        switch type {
        case kAudioDeviceTransportTypeBuiltIn: return "Built-in"
        case kAudioDeviceTransportTypeUSB: return "USB"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "Bluetooth"
        case kAudioDeviceTransportTypeAggregate: return "Aggregate"
        case kAudioDeviceTransportTypeVirtual: return "Virtual"
        default: return "Other"
        }
    }
}

/// Plays agent speech through the capture engine, so Apple's voice-processing echo canceller
/// has the exact playback signal as its reference and removes it from the microphone.
@MainActor
public final class EngineClipPlayer: AudioClipPlaying {
    private let engine: AVAudioEngine
    private let node = AVAudioPlayerNode()
    private var continuation: CheckedContinuation<Void, Error>?
    private var playToken = 0

    public init(engine: AVAudioEngine) {
        self.engine = engine
        engine.attach(node)
    }

    var outputLabel: String { "speakers (echo-cancelled)" }
    var engineRunning: Bool { engine.isRunning }

    nonisolated static func fileExtension(for data: Data) -> String {
        let head = [UInt8](data.prefix(4))
        if head.starts(with: Array("RIFF".utf8)) { return "wav" }
        if head.starts(with: Array("OggS".utf8)) { return "ogg" }
        return "mp3"
    }

    public func play(_ data: Data, volume: Float) async throws {
        try Task.checkCancellation()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("meetmind-\(UUID().uuidString).\(Self.fileExtension(for: data))")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try AVAudioFile(forReading: url)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw TTSError.playbackFailed("could not allocate audio buffer")
        }
        try file.read(into: buffer)
        engine.disconnectNodeOutput(node)
        engine.connect(node, to: engine.mainMixerNode, format: buffer.format)
        node.volume = volume
        if !engine.isRunning { try engine.start() }
        let seconds = Double(buffer.frameLength) / buffer.format.sampleRate
        let started = ContinuousClock.now
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                continuation = c
                node.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
                    Task { @MainActor in self?.finish(nil) }
                }
                node.play()
                // Watchdog: if the device stops (route change, sleep, another app taking it), the
                // completion callback never fires. Never let one clip block all later speech.
                playToken &+= 1
                let token = playToken
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(seconds + 3))
                    // Only this clip's watchdog may end this clip (not a later sentence).
                    guard let self, self.playToken == token, self.continuation != nil else { return }
                    Log("speech").warning("playback did not complete on \(self.outputLabel) after \(String(format: "%.1f", seconds + 3)) s; engine running=\(self.engineRunning). Continuing.")
                    self.node.stop()
                    self.finish(nil)
                }
            }
        } onCancel: {
            Task { @MainActor in self.stop() }
        }
        Log("speech").info("played \(String(format: "%.1f", seconds)) s on \(outputLabel) in \(started.duration(to: .now))")
    }

    public func stop() {
        node.stop()
        finish(CancellationError())
    }

    private func finish(_ error: Error?) {
        guard let c = continuation else { return }
        continuation = nil
        if let error { c.resume(throwing: error) } else { c.resume() }
    }

    /// Stops playback and disconnects the node. Detaching a node from a running voice-processing
    /// engine raises an AVFoundation exception, so the node stays attached until the engine is
    /// released together with the capture session.
    public func detach() {
        stop()
        engine.disconnectNodeOutput(node)
    }
}


/// Plays agent speech on a specific output device — e.g. the BlackHole virtual cable, which the
/// guest participant in Teams uses as its microphone, so the whole call hears MeetMind.
@MainActor
public final class DeviceClipPlayer: AudioClipPlaying {
    let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private var continuation: CheckedContinuation<Void, Error>?
    private var playToken = 0
    public let deviceName: String

    public init(outputDeviceUID: String) throws {
        guard var deviceID = AudioDevices.deviceID(forUID: outputDeviceUID), let unit = engine.outputNode.audioUnit else {
            throw TTSError.playbackFailed("output device not found")
        }
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                          &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr else { throw TTSError.playbackFailed("could not select output device (\(status))") }
        deviceName = AudioDevices.outputDevices().first { $0.id == outputDeviceUID }?.name ?? outputDeviceUID
        engine.attach(node)
    }

    var outputLabel: String { deviceName }
    var engineRunning: Bool { engine.isRunning }

    public func play(_ data: Data, volume: Float) async throws {
        try Task.checkCancellation()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("meetmind-\(UUID().uuidString).\(EngineClipPlayer.fileExtension(for: data))")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try AVAudioFile(forReading: url)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw TTSError.playbackFailed("could not allocate audio buffer")
        }
        try file.read(into: buffer)
        engine.disconnectNodeOutput(node)
        engine.connect(node, to: engine.mainMixerNode, format: buffer.format)
        node.volume = volume
        if !engine.isRunning { try engine.start() }
        let seconds = Double(buffer.frameLength) / buffer.format.sampleRate
        let started = ContinuousClock.now
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                continuation = c
                node.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
                    Task { @MainActor in self?.finish(nil) }
                }
                node.play()
                // Watchdog: if the device stops (route change, sleep, another app taking it), the
                // completion callback never fires. Never let one clip block all later speech.
                playToken &+= 1
                let token = playToken
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(seconds + 3))
                    // Only this clip's watchdog may end this clip (not a later sentence).
                    guard let self, self.playToken == token, self.continuation != nil else { return }
                    Log("speech").warning("playback did not complete on \(self.outputLabel) after \(String(format: "%.1f", seconds + 3)) s; engine running=\(self.engineRunning). Continuing.")
                    self.node.stop()
                    self.finish(nil)
                }
            }
        } onCancel: {
            Task { @MainActor in self.stop() }
        }
        Log("speech").info("played \(String(format: "%.1f", seconds)) s on \(outputLabel) in \(started.duration(to: .now))")
    }

    public func stop() {
        node.stop()
        finish(CancellationError())
    }

    public func shutdown() {
        stop()
        engine.stop()
    }

    private func finish(_ error: Error?) {
        guard let c = continuation else { return }
        continuation = nil
        if let error { c.resume(throwing: error) } else { c.resume() }
    }
}


/// Plays each clip on two outputs at once (e.g. into the call via BlackHole and on this Mac).
@MainActor
public final class MirrorClipPlayer: AudioClipPlaying {
    private let primary: any AudioClipPlaying
    private let secondary: any AudioClipPlaying

    public init(primary: any AudioClipPlaying, secondary: any AudioClipPlaying) {
        self.primary = primary
        self.secondary = secondary
    }

    public func play(_ data: Data, volume: Float) async throws {
        let local = Task { @MainActor in try? await self.secondary.play(data, volume: volume) }
        defer { local.cancel() }
        try await primary.play(data, volume: volume)
        _ = await local.value
    }

    public func stop() {
        primary.stop()
        secondary.stop()
    }
}
