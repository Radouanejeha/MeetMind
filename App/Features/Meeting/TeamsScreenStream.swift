import AppKit
import CoreMedia
import MeetMindCore
import Observation
import QuartzCore
import ScreenCaptureKit
import SwiftUI

/// Real-time stream of the Microsoft Teams meeting window, shown inside MeetMind (Screen tab and
/// the large "Teams Screen" window). Only the Teams window is captured; nothing is stored.
@MainActor
@Observable
final class TeamsScreenStream {
    enum Status: Equatable {
        case stopped
        case searching
        case live(String)
        case noTeams
        case failed(String)
    }

    private(set) var status: Status = .stopped
    private(set) var aspectRatio: CGFloat = 16 / 9

    @ObservationIgnored private var viewers = 0
    @ObservationIgnored private var stream: SCStream?
    @ObservationIgnored private var sink: FrameSink?
    @ObservationIgnored private var windowID: CGWindowID?
    @ObservationIgnored private var windowSize: CGSize = .zero
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private let layers = NSHashTable<CALayer>.weakObjects()
    @ObservationIgnored private let log = Log("teams-screen")

    // MARK: Viewers

    func addViewer() {
        viewers += 1
        if viewers == 1 { start() }
    }

    func removeViewer() {
        viewers = max(0, viewers - 1)
        if viewers == 0 { stop() }
    }

    func attach(_ layer: CALayer) { layers.add(layer) }
    func detach(_ layer: CALayer) { layers.remove(layer) }

    fileprivate func show(_ surface: IOSurface) {
        for layer in layers.allObjects { layer.contents = surface }
    }

    // MARK: Lifecycle

    private func start() {
        status = .searching
        monitor?.cancel()
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func stop() {
        monitor?.cancel()
        monitor = nil
        Task { [stream] in try? await stream?.stopCapture() }
        stream = nil
        sink = nil
        windowID = nil
        status = .stopped
        for layer in layers.allObjects { layer.contents = nil }
    }

    /// Follows the Teams window: starts the stream when it appears, switches when a better window
    /// (e.g. the guest meeting window) opens, and resizes when the window is resized.
    private func refresh() async {
        let window: SCWindow?
        do { window = try await ScreenSources.teamsWindow() } catch {
            status = .failed("Screen Recording permission is needed: System Settings → Privacy & Security → Screen & System Audio Recording → MeetMind AI.")
            return
        }
        guard viewers > 0 else { return }
        guard let window else {
            if stream != nil { try? await stream?.stopCapture(); stream = nil; sink = nil; windowID = nil }
            for layer in layers.allObjects { layer.contents = nil }
            status = .noTeams
            return
        }
        let title = Self.title(window)
        if window.windowID == windowID, let stream {
            if abs(window.frame.width - windowSize.width) > 8 || abs(window.frame.height - windowSize.height) > 8 {
                windowSize = window.frame.size
                aspectRatio = max(0.3, window.frame.width / max(window.frame.height, 1))
                try? await stream.updateConfiguration(Self.configuration(for: window))
            }
            status = .live(title)
            return
        }
        do {
            try? await stream?.stopCapture()
            let sink = FrameSink { [weak self] surface in self?.show(surface) }
            let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: Self.configuration(for: window), delegate: nil)
            try stream.addStreamOutput(sink, type: .screen, sampleHandlerQueue: sink.queue)
            try await stream.startCapture()
            self.stream = stream
            self.sink = sink
            windowID = window.windowID
            windowSize = window.frame.size
            aspectRatio = max(0.3, window.frame.width / max(window.frame.height, 1))
            status = .live(title)
            log.info("streaming the Teams window")
        } catch {
            status = .failed("Could not show the Teams window: \(error.localizedDescription)")
        }
    }

    private static func configuration(for window: SCWindow) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        let scale = min(2, 2_560 / max(window.frame.width, 1))
        config.width = max(2, Int(window.frame.width * scale) / 2 * 2)
        config.height = max(2, Int(window.frame.height * scale) / 2 * 2)
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = 5
        config.showsCursor = true
        config.capturesAudio = false
        return config
    }

    private static func title(_ w: SCWindow) -> String {
        let t = (w.title ?? "").replacingOccurrences(of: "| Microsoft Teams", with: "").trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? (w.owningApplication?.applicationName ?? "Microsoft Teams") : t
    }
}

/// Receives frames on a background queue and hands each complete frame's IOSurface to the UI.
private final class FrameSink: NSObject, SCStreamOutput, @unchecked Sendable {
    let queue = DispatchQueue(label: "ai.meetmind.teams-screen", qos: .userInteractive)
    private let deliver: @MainActor (IOSurface) -> Void

    init(deliver: @escaping @MainActor (IOSurface) -> Void) { self.deliver = deliver }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pixelBuffer = sampleBuffer.imageBuffer,
              let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() else { return }
        let box = SurfaceBox(surface: surface as IOSurface)
        let deliver = deliver
        DispatchQueue.main.async { MainActor.assumeIsolated { deliver(box.surface) } }
    }
}

private struct SurfaceBox: @unchecked Sendable { let surface: IOSurface }

// MARK: - Views

/// Layer-backed view that displays the live frames.
private struct TeamsScreenLayerView: NSViewRepresentable {
    let stream: TeamsScreenStream

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        let layer = CALayer()
        layer.contentsGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
        view.layer = layer
        stream.attach(layer)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        if let layer = nsView.layer { MainActor.assumeIsolated { layer.contents = nil } }
    }
}

/// Live Teams window with status messages; starts/stops the stream with its visibility.
struct LiveTeamsScreen: View {
    @Environment(AppEnvironment.self) private var env
    var fill = false

    var body: some View {
        let stream = env.teamsScreen
        ZStack {
            Color.black
            TeamsScreenLayerView(stream: stream)
            switch stream.status {
            case .live: EmptyView()
            case .stopped, .searching: overlay("Looking for the Teams window…", systemImage: "magnifyingglass", progress: true)
            case .noTeams: overlay("Open your Teams meeting to see it here.\nOnly the Teams window is shown — no other app or screen is read.", systemImage: "video.slash")
            case .failed(let message): overlay(message, systemImage: "exclamationmark.triangle")
            }
        }
        .aspectRatio(fill ? nil : stream.aspectRatio, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: fill ? 0 : 8))
        .onAppear { stream.addViewer() }
        .onDisappear { stream.removeViewer() }
    }

    private func overlay(_ text: String, systemImage: String, progress: Bool = false) -> some View {
        VStack(spacing: 8) {
            if progress { ProgressView().controlSize(.small).tint(.white) } else { Image(systemName: systemImage).font(.title2) }
            Text(text).font(.caption).multilineTextAlignment(.center)
        }
        .foregroundStyle(.white.opacity(0.85))
        .padding()
    }
}

/// The large, separate "Teams Screen" window.
struct TeamsScreenWindowView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        LiveTeamsScreen(fill: true)
            .frame(minWidth: 640, minHeight: 400)
            .navigationTitle(env.teamsScreen.liveTitle.map { "Teams — \($0)" } ?? "Teams Screen")
            .background(Color.black)
    }
}

extension TeamsScreenStream {
    var liveTitle: String? { if case .live(let t) = status { t } else { nil } }
}
