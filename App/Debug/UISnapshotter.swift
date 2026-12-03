#if DEBUG
import AppKit
import SwiftUI

/// Debug-only UI review: `open --env MEETMIND_UI_SNAPSHOTS=/path "MeetMind AI.app"` visits every
/// sidebar screen and writes a PNG of the main window for each. An app may always capture its own
/// windows, so no Screen Recording permission is needed.
@MainActor
enum UISnapshotter {
    static func runIfRequested(_ env: AppEnvironment) {
        guard let dir = ProcessInfo.processInfo.environment["MEETMIND_UI_SNAPSHOTS"], !dir.isEmpty else { return }
        let output = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let width = Double(ProcessInfo.processInfo.environment["MEETMIND_UI_WIDTH"] ?? "") ?? 1440
        let height = Double(ProcessInfo.processInfo.environment["MEETMIND_UI_HEIGHT"] ?? "") ?? 900
        Task {
            try? await Task.sleep(for: .seconds(3))
            let candidates = NSApp.windows.filter { $0.isVisible && $0.styleMask.contains(.titled) && !$0.title.contains("Presentation") && $0.frame.width > 600 }
            guard let window = candidates.max(by: { $0.frame.width < $1.frame.width }) else {
                try? "no window: \(NSApp.windows.map { "\($0.title) \($0.frame)" })".write(to: output.appendingPathComponent("ERROR.txt"), atomically: true, encoding: .utf8)
                return
            }
            window.setFrame(NSRect(x: 40, y: 40, width: width, height: height), display: true)
            for (index, item) in SidebarItem.allCases.enumerated() {
                if item == .settings { env.settingsTab = .agent }
                env.selection = item
                try? await Task.sleep(for: .seconds(item == .dashboard || item == .aiModels ? 4 : 2.5))
                capture(window, to: output.appendingPathComponent(String(format: "%02d-%@.png", index + 1, item.rawValue)))
            }
            // Live AI Agent → Chat tab.
            UserDefaults.standard.set("Chat", forKey: "liveAgentTab")
            env.selection = .dashboard
            try? await Task.sleep(for: .seconds(1))
            env.selection = .liveAgent
            try? await Task.sleep(for: .seconds(2.5))
            capture(window, to: output.appendingPathComponent("13-liveAgent-chat.png"))
            // Same screen with a long, multi-line question typed in the composer.
            let previousDraft = env.assistant?.draft ?? ""
            env.assistant?.draft = "What are the main risks in the payment integration rollout, and what should we check first?\nPlease compare with what we discussed in the previous meeting about the card gateway timeouts and the Android release."
            try? await Task.sleep(for: .seconds(1))
            capture(window, to: output.appendingPathComponent("14-liveAgent-chat-typing.png"))
            env.assistant?.draft = previousDraft
            UserDefaults.standard.set("Meeting", forKey: "liveAgentTab")
            env.selection = .dashboard
            try? "done".write(to: output.appendingPathComponent("DONE"), atomically: true, encoding: .utf8)
        }
    }

    static func capture(_ window: NSWindow, to url: URL) {
        guard let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}
#endif
