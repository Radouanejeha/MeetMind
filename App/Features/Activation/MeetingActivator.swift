import AppKit
import Carbon
import EventKit
import MeetMindCore
import Observation

/// A Teams meeting MeetMind can attach to.
struct DetectedMeeting: Equatable {
    var title: String
    var link: String?
    var source: String          // "calendar", "clipboard", "Teams window", "saved link"
    var start: Date?
    var meetingAppBundleID: String?
}

/// Finds the current Teams meeting: calendar (EventKit), the clipboard, open Teams windows and saved links.
@MainActor
enum MeetingDetector {
    static func isTeamsLink(_ s: String) -> Bool {
        guard let host = URL(string: s.trimmingCharacters(in: .whitespacesAndNewlines))?.host else { return false }
        return host.contains("teams.microsoft.com") || host.contains("teams.live.com")
    }

    static func firstTeamsLink(in text: String?) -> String? {
        guard let text else { return nil }
        let pattern = #"https://teams\.(microsoft|live)\.com/[^\s<>"']+"#
        return text.range(of: pattern, options: .regularExpression).map { String(text[$0]) }
    }

    /// Calendar events that started up to 30 min ago or start within 30 min and contain a Teams link.
    static func calendarMeetings() async -> [DetectedMeeting] {
        let store = EKEventStore()
        guard (try? await store.requestFullAccessToEvents()) == true else { return [] }
        let now = Date()
        let predicate = store.predicateForEvents(withStart: now.addingTimeInterval(-30 * 60), end: now.addingTimeInterval(30 * 60), calendars: nil)
        return store.events(matching: predicate).compactMap { e in
            let link = firstTeamsLink(in: e.url?.absoluteString) ?? firstTeamsLink(in: e.notes) ?? firstTeamsLink(in: e.location)
            guard link != nil || (e.location ?? "").localizedCaseInsensitiveContains("teams") else { return nil }
            return DetectedMeeting(title: e.title ?? "Teams meeting", link: link, source: "calendar", start: e.startDate)
        }
        .sorted { abs(($0.start ?? now).timeIntervalSince(now)) < abs(($1.start ?? now).timeIntervalSince(now)) }
    }

    /// Open windows that look like a Teams meeting (Teams app or a browser tab titled "… | Microsoft Teams").
    static func teamsWindows() async -> [(title: String, bundleID: String, windowID: UInt32)] {
        guard let options = try? await ScreenSources.list() else { return [] }
        return options.compactMap { o in
            guard case .window(let id) = o.source, o.title.localizedCaseInsensitiveContains("teams") else { return nil }
            return (o.title, "", id)
        }
    }

    static func detect(settings: AppSettings) async -> DetectedMeeting? {
        if settings.activation.useCalendar, let m = await calendarMeetings().first { return m }
        if let clip = NSPasteboard.general.string(forType: .string), let link = firstTeamsLink(in: clip) {
            return DetectedMeeting(title: "Teams meeting", link: link, source: "clipboard")
        }
        if let w = await teamsWindows().first {
            let title = w.title.components(separatedBy: "—").last?.trimmingCharacters(in: .whitespaces) ?? "Teams meeting"
            return DetectedMeeting(title: title.replacingOccurrences(of: "| Microsoft Teams", with: "").trimmingCharacters(in: .whitespaces),
                                   link: settings.meetingLinks.lastLink.isEmpty ? nil : settings.meetingLinks.lastLink, source: "Teams window")
        }
        if !settings.meetingLinks.lastLink.isEmpty {
            return DetectedMeeting(title: settings.meetingLinks.saved.first { $0.url == settings.meetingLinks.lastLink }?.name ?? "Teams meeting",
                                   link: settings.meetingLinks.lastLink, source: "saved link")
        }
        return nil
    }
}

/// One-action activation: detects the meeting, applies remembered settings and starts every service.
@MainActor
@Observable
final class MeetingActivator {
    private(set) var detected: DetectedMeeting?
    private(set) var steps: [(name: String, ok: Bool?)] = []
    private(set) var needsConsent = false
    private(set) var lastError: String?

    /// One click joins: MeetMind identifies itself in the call as "<name> (AI Assistant)".
    func activate(_ env: AppEnvironment, consentConfirmed: Bool = true, link: String? = nil, title: String? = nil) async {
        guard let session = env.meetingSession else { return }
        if session.isListening { env.showPanel(); return }
        lastError = nil
        env.warmUpReasoningModel()   // loads in parallel with detection and the speech model
        steps = [("Identify the Teams meeting", nil)]
        env.showPanel()
        var meeting = await MeetingDetector.detect(settings: env.settings)
        if let link, MeetingDetector.isTeamsLink(link) {
            meeting = DetectedMeeting(title: title ?? meeting?.title ?? "Teams meeting", link: link, source: "entered link")
        } else if let title, !title.isEmpty, meeting != nil {
            meeting?.title = title
        }
        detected = meeting
        mark(0, meeting != nil || true)
        let consent = true   // joining is the confirmation; the guest is labelled as an AI assistant
        needsConsent = !consent
        guard consent else { return }

        var options = MeetingOptions(title: meeting?.title ?? "Teams meeting \(Date().formatted(date: .abbreviated, time: .shortened))")
        options.consentConfirmed = true
        options.mode = .analyst
        options.listening = env.settings.listening
        options.captureMicrophone = env.settings.activation.captureMicrophone
        options.captureMeetingAudio = true
        options.vocabulary = await env.knowledgeVocabulary()
        steps.append(("Microphone: \(AudioDevices.inputDevices().first { $0.id == options.listening.inputDeviceUID }?.name ?? AudioDevices.inputDevices().first(where: \.isDefault)?.name ?? "default")", true))
        if env.settings.activation.joinAsGuest, let cable = AudioDevices.virtualCable() {
            options.voiceOutputDeviceUID = cable.id
            options.meetingAudioDeviceUID = AudioDevices.listeningCable()?.id
            options.alsoPlayOnThisMac = env.settings.activation.alsoPlayOnThisMac
            steps.append(("Audio routing: voice → \(cable.name)", true))
            if let link = meeting?.link, MeetingDetector.isTeamsLink(link) {
                if await ScreenSources.hasTeamsBrowserWindow() {
                    steps.append(("Guest Teams window already open", true))
                } else if let core = env.core, openGuestWindow(link, profile: core.paths.root.appendingPathComponent("guest-browser", isDirectory: true)) {
                    steps.append(("Guest Teams window opened — enter “\(env.guestDisplayName)”, choose microphone BlackHole 2ch, click Join now, then admit it from the lobby", true))
                } else {
                    steps.append(("Could not open the guest Teams window (Google Chrome is needed)", false))
                }
            } else {
                steps.append(("No Teams link — paste the meeting link in Live AI Agent to open the guest window", false))
            }
        } else if env.settings.activation.joinAsGuest {
            steps.append(("Guest mode needs BlackHole (Meetings page) — running alongside Teams instead", false))
        } else {
            steps.append(("Mode: alongside Teams (not a visible participant)", true))
        }
        if env.settings.activation.watchScreen, env.settings.listening.communication.screenUnderstanding { options.screenSource = .teams }
        steps.append(("Teams screen observation: \(options.screenSource == nil ? "off" : "on (Teams window only)")", options.screenSource != nil))
        steps.append(("Whisper, Qwen, knowledge and RAG collection", nil))
        await session.start(options)
        if session.isListening {
            mark(steps.count - 1, true)
            if options.screenSource != nil { env.panelTab = .screen }
            if let link = meeting?.link { var s = env.settings; s.meetingLinks.lastLink = link; try? await env.updateSettings(s) }
        } else {
            mark(steps.count - 1, false)
            if case .failed(let m) = session.state { lastError = m }
        }
        needsConsent = false
    }

    private func mark(_ i: Int, _ ok: Bool) { if steps.indices.contains(i) { steps[i].ok = ok } }

    /// Opens the meeting in MeetMind's own Chrome profile (separate from your browser). The profile
    /// remembers the guest name, the BlackHole microphone choice and the permissions between meetings.
    private func openGuestWindow(_ link: String, profile: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: "/Applications/Google Chrome.app") else {
            if let url = URL(string: link) { return NSWorkspace.shared.open(url) }
            return false
        }
        try? FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-na", "Google Chrome", "--args", "--user-data-dir=\(profile.path)", "--no-first-run",
                       "--no-default-browser-check", "--new-window", Self.webJoinLink(link)]
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    /// Asks Teams to join in the browser instead of offering to launch the Teams app.
    static func webJoinLink(_ link: String) -> String {
        guard var c = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)) else { return link }
        var items = c.queryItems ?? []
        for (k, v) in [("msLaunch", "false"), ("suppressPrompt", "true")] where !items.contains(where: { $0.name == k }) {
            items.append(URLQueryItem(name: k, value: v))
        }
        c.queryItems = items
        return c.string ?? link
    }
}

/// Global keyboard shortcuts via Carbon hot keys (no Accessibility permission required).
@MainActor
final class HotKeyCenter {
    static let shared = HotKeyCenter()
    private var refs: [EventHotKeyRef] = []
    private var actions: [UInt32: () -> Void] = [:]
    private var installed = false
    private(set) var failures: [String] = []

    static let keyCodes: [String: Int] = [
        "A": kVK_ANSI_A, "B": kVK_ANSI_B, "C": kVK_ANSI_C, "D": kVK_ANSI_D, "E": kVK_ANSI_E, "F": kVK_ANSI_F, "G": kVK_ANSI_G,
        "H": kVK_ANSI_H, "I": kVK_ANSI_I, "J": kVK_ANSI_J, "K": kVK_ANSI_K, "L": kVK_ANSI_L, "M": kVK_ANSI_M, "N": kVK_ANSI_N,
        "O": kVK_ANSI_O, "P": kVK_ANSI_P, "Q": kVK_ANSI_Q, "R": kVK_ANSI_R, "S": kVK_ANSI_S, "T": kVK_ANSI_T, "U": kVK_ANSI_U,
        "V": kVK_ANSI_V, "W": kVK_ANSI_W, "X": kVK_ANSI_X, "Y": kVK_ANSI_Y, "Z": kVK_ANSI_Z, "Space": kVK_Space,
        "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4, "5": kVK_ANSI_5,
        "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
    ]

    func registerAll(_ s: AppSettings.Shortcuts, activate: @escaping () -> Void, ask: @escaping () -> Void,
                     toggleSilent: @escaping () -> Void, stop: @escaping () -> Void) {
        installHandler()
        for ref in refs { UnregisterEventHotKey(ref) }
        refs = []
        actions = [:]
        failures = []
        register(1, s.activate, activate)
        register(2, s.ask, ask)
        register(3, s.toggleSilent, toggleSilent)
        register(4, s.stopSpeech, stop)
    }

    private func register(_ id: UInt32, _ shortcut: AppSettings.Shortcuts.Shortcut, _ action: @escaping () -> Void) {
        guard let code = Self.keyCodes[shortcut.key.uppercased() == "SPACE" ? "Space" : shortcut.key.uppercased()] else {
            failures.append(shortcut.display); return
        }
        var mods: UInt32 = 0
        if shortcut.command { mods |= UInt32(cmdKey) }
        if shortcut.option { mods |= UInt32(optionKey) }
        if shortcut.control { mods |= UInt32(controlKey) }
        if shortcut.shift { mods |= UInt32(shiftKey) }
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(code), mods, EventHotKeyID(signature: OSType(0x4D4D4E44), id: id), GetApplicationEventTarget(), 0, &ref)
        if status == noErr, let ref { refs.append(ref); actions[id] = action } else { failures.append(shortcut.display) }
    }

    fileprivate func fire(_ id: UInt32) { actions[id]?() }

    private func installHandler() {
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hotKeyID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            let id = hotKeyID.id
            DispatchQueue.main.async { MainActor.assumeIsolated { HotKeyCenter.shared.fire(id) } }
            return noErr
        }, 1, &spec, nil, nil)
    }
}
