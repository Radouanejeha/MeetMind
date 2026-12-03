import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// What to watch for shared-screen content. Only Microsoft Teams windows are ever read.
public enum ScreenSource: Sendable, Hashable {
    /// The Teams meeting window, found again before every capture (survives windows reopening).
    case teams
    /// One specific Teams window.
    case window(UInt32)
}

public struct ScreenSourceOption: Sendable, Hashable, Identifiable {
    public let source: ScreenSource
    public let title: String
    public var id: String {
        switch source {
        case .teams: "teams"
        case .window(let w): "window-\(w)"
        }
    }
}

public enum ScreenSources {
    static let teamsApps: Set<String> = ["com.microsoft.teams2", "com.microsoft.teams"]
    static let browsers: Set<String> = ["com.google.Chrome", "com.google.Chrome.canary", "com.microsoft.edgemac", "com.apple.Safari",
                                        "company.thebrowser.Browser", "org.mozilla.firefox", "com.brave.Browser"]

    /// True for a Microsoft Teams window: the Teams app, or a browser window showing Teams
    /// (e.g. MeetMind's guest window). Every other app and the desktop are never captured.
    public static func isTeams(bundleID: String?, title: String?) -> Bool {
        guard let bundleID else { return false }
        if teamsApps.contains(bundleID) { return true }
        guard browsers.contains(bundleID), let title else { return false }
        return title.localizedCaseInsensitiveContains("microsoft teams") || title.range(of: #"\bteams\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Ranking among Teams windows: the browser guest window first (it shows what anyone shares,
    /// including you), then a meeting/call window, then the largest.
    static func teamsScore(bundleID: String?, title: String?, area: Double) -> Double {
        var score = area / 10_000_000
        if let bundleID, browsers.contains(bundleID) { score += 3 }
        let t = (title ?? "").lowercased()
        if t.contains("meeting") || t.contains("call") || t.contains("réunion") || t.contains("اجتماع") { score += 2 }
        return score
    }

    static func teamsWindows(_ content: SCShareableContent) -> [SCWindow] {
        let own = Bundle.main.bundleIdentifier
        return content.windows
            .filter { w in
                let bundle = w.owningApplication?.bundleIdentifier
                return bundle != own && w.windowLayer == 0 && w.frame.width > 400 && w.frame.height > 300 && isTeams(bundleID: bundle, title: w.title)
            }
            .sorted {
                teamsScore(bundleID: $0.owningApplication?.bundleIdentifier, title: $0.title, area: $0.frame.width * $0.frame.height)
                    > teamsScore(bundleID: $1.owningApplication?.bundleIdentifier, title: $1.title, area: $1.frame.width * $1.frame.height)
            }
    }

    /// The best Teams window right now: the one showing content (a shared slide or dashboard),
    /// never a lobby or join page. With several Teams windows they are compared by what they show.
    public static func teamsWindow() async throws -> SCWindow? {
        let windows = teamsWindows(try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true))
        guard windows.count > 1 else { return windows.first }
        let ids = windows.map(\.windowID)
        if let cached = await WindowChooser.shared.cached(ids), let window = windows.first(where: { $0.windowID == cached }) { return window }
        var best: (window: SCWindow, score: Int)?
        for window in windows.prefix(4) {
            guard let frame = try? await capture(window) else { continue }
            let score = contentScore(ocr(frame.jpeg))
            if best == nil || score > best!.score { best = (window, score) }
        }
        let chosen = best?.window ?? windows[0]
        await WindowChooser.shared.remember(chosen.windowID, among: ids)
        return chosen
    }

    static let lobbyPattern = try! NSRegularExpression(
        pattern: #"(waiting for (the )?(host|organi[sz]er|someone)|let you in|someone in the meeting should|join now|ready to join|choose your (audio|video)|audio and video settings|your camera is (turned )?off|your mic(rophone)? is (muted|off)|enter your name|type your name|computer audio|phone audio|don't use audio|you're in the lobby|in the lobby|admit you)"#,
        options: [.caseInsensitive])

    /// A Teams lobby / pre-join page (nothing shared is visible there).
    public static func isLobbyPage(_ ocr: String) -> Bool {
        lobbyPattern.numberOfMatches(in: ocr, range: NSRange(ocr.startIndex..., in: ocr)) >= 1
    }

    /// How much real content a window shows: content words, minus a large penalty for lobby pages.
    static func contentScore(_ ocr: String) -> Int {
        let words = ocr.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).filter { $0.count > 2 }.count
        return isLobbyPage(ocr) ? words - 1_000 : words
    }

    /// True when a browser window showing Teams (MeetMind's guest window) is open, even if it is
    /// minimised or on another Space.
    public static func hasTeamsBrowserWindow() async -> Bool {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) else { return false }
        return content.windows.contains { w in
            guard let bundle = w.owningApplication?.bundleIdentifier, browsers.contains(bundle) else { return false }
            return w.frame.width > 400 && isTeams(bundleID: bundle, title: w.title)
        }
    }

    static func title(of w: SCWindow) -> String {
        let app = w.owningApplication?.applicationName ?? "Teams"
        return String(((w.title ?? "").isEmpty ? app : "\(app) — \(w.title ?? "")").prefix(80))
    }

    /// Teams windows that can be watched (automatic choice first). No displays, no other apps.
    public static func list() async throws -> [ScreenSourceOption] {
        let windows = teamsWindows(try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true))
        return [ScreenSourceOption(source: .teams, title: "Teams meeting window (automatic)")]
            + windows.map { ScreenSourceOption(source: .window($0.windowID), title: title(of: $0)) }
    }

    /// One downscaled screenshot (JPEG) of the source, or nil if it is no longer available.
    public static func capture(_ source: ScreenSource, maxWidth: Int = 1600) async throws -> (jpeg: Data, fingerprint: [UInt8])? {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let window: SCWindow?
        switch source {
        case .teams: window = try await teamsWindow()
        case .window(let id): window = teamsWindows(content).first { $0.windowID == id }
        }
        guard let window else { return nil }
        return try await capture(window, maxWidth: maxWidth)
    }

    static func capture(_ window: SCWindow, maxWidth: Int = 1600) async throws -> (jpeg: Data, fingerprint: [UInt8])? {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let size = window.frame.size
        let config = SCStreamConfiguration()
        let scale = min(1, Double(maxWidth) / max(size.width, 1))
        config.width = max(2, Int(size.width * scale * 2) / 2)
        config.height = max(2, Int(size.height * scale * 2) / 2)
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        guard let jpeg = jpegData(image) else { return nil }
        return (jpeg, ImageHash.fingerprint(image))
    }

    static func jpegData(_ image: CGImage, quality: Double = 0.8) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    static func cgImage(_ jpeg: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    /// On-device OCR of a captured frame (Apple Vision).
    public static func ocr(_ jpeg: Data) -> String {
        guard let image = cgImage(jpeg) else { return "" }
        return DocumentParser.ocr(image) ?? ""
    }
}

/// Perceptual difference hash: detects real content changes (new slide) and ignores noise.
public enum ImageHash {
    public static func dHash(_ image: CGImage) -> UInt64 {
        let w = 9, h = 8
        var pixels = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return 0 }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var hash: UInt64 = 0
        for y in 0..<h {
            for x in 0..<(w - 1) where pixels[y * w + x] > pixels[y * w + x + 1] {
                hash |= 1 << UInt64(y * 8 + x)
            }
        }
        return hash
    }

    public static func distance(_ a: UInt64, _ b: UInt64) -> Int { (a ^ b).nonzeroBitCount }

    /// 64×36 grayscale thumbnail: fine enough to notice changed text on a same-template slide.
    public static func fingerprint(_ image: CGImage) -> [UInt8] {
        let w = 64, h = 36
        var pixels = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return pixels }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return pixels
    }

    /// Fraction (0…1) of thumbnail pixels that changed noticeably.
    public static func changedFraction(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 1 }
        let changed = zip(a, b).filter { abs(Int($0) - Int($1)) > 12 }.count
        return Double(changed) / Double(a.count)
    }
}

/// Decides when a frame is worth analysing: the content changed and then stayed stable
/// (so slide transitions and scrolling are not analysed half-way).
public struct ScreenChangeDetector: Sendable {
    /// Share of the thumbnail that must differ from the last analysed frame.
    public var changeThreshold = 0.01
    /// Max difference between consecutive frames to count as "settled".
    public var stableThreshold = 0.004
    public var minimumInterval: TimeInterval = 10
    private var lastAnalysed: [UInt8]?
    private var previous: [UInt8]?
    private var lastAnalysisAt: Date?

    public init() {}

    public mutating func shouldAnalyse(_ fingerprint: [UInt8], at now: Date) -> Bool {
        defer { previous = fingerprint }
        let stable = previous.map { ImageHash.changedFraction($0, fingerprint) <= stableThreshold } ?? false
        let changed = lastAnalysed.map { ImageHash.changedFraction($0, fingerprint) > changeThreshold } ?? true
        let rested = lastAnalysisAt.map { now.timeIntervalSince($0) >= minimumInterval } ?? true
        guard stable, changed, rested else { return false }
        lastAnalysed = fingerprint
        lastAnalysisAt = now
        return true
    }
}

/// Describes a captured frame with the local vision-language model, grounded by OCR text.
public struct ScreenAnalyzer: Sendable {
    let client: OllamaClient
    let model: String

    public init(client: OllamaClient, model: String) {
        self.client = client
        self.model = model
    }

    public static let prompt = """
    You are looking at a screen shared in a business meeting. Describe what is shown so that someone who cannot see it understands it.
    - Say what it is (slide, dashboard, spreadsheet, document, chart, application) and its title.
    - List the key figures, KPIs, labels and trends that are visible. Copy numbers exactly; use the OCR text to read them correctly.
    - For charts: what is measured, the period, and the visible trend.
    - Only describe what is visible. Do not guess hidden values. At most 8 short lines, no markdown headings.
    - Ignore the video-call interface: participant tiles and names, camera, microphone and mute icons, toolbars and chat. Never report anyone's camera or microphone status.
    """

    public func describe(jpeg: Data, ocrText: String) async throws -> String {
        var text = Self.prompt
        if !ocrText.isEmpty { text += "\n\nOCR text from the screen (may contain errors):\n\(ocrText.prefix(3_000))" }
        let request = ChatRequest(model: model, messages: [ChatMessage(role: .user, content: text, images: [jpeg.base64EncodedString()])],
                                  think: false, options: GenerationOptions(temperature: 0.1, numCtx: GenerationOptions.sharedContext, numPredict: 400), keepAlive: "30m")
        return (try await client.chat(request).message?.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Remembers which Teams window shows content, re-checking every few seconds (OCR of each
/// candidate is too costly to repeat on every frame).
actor WindowChooser {
    static let shared = WindowChooser()
    private var chosen: UInt32?
    private var candidates: Set<UInt32> = []
    private var checkedAt = Date.distantPast

    func cached(_ ids: [UInt32]) -> UInt32? {
        guard let chosen, Set(ids) == candidates, Date().timeIntervalSince(checkedAt) < 10 else { return nil }
        return chosen
    }

    func remember(_ id: UInt32, among ids: [UInt32]) {
        chosen = id
        candidates = Set(ids)
        checkedAt = Date()
    }
}
