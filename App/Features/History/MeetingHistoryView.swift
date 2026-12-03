import AppKit
import MeetMindCore
import SwiftUI

struct MeetingHistoryView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var meetings: [MeetingRecord] = []
    @State private var selectedID: UUID?
    @State private var entries: [TranscriptEntry] = []
    @State private var summary: MeetingSummary?
    @State private var search = ""
    @State private var hits: [(MeetingRecord, TranscriptEntry)] = []
    @State private var actions: [(MeetingRecord, ActionItem)] = []
    @State private var showActions = false
    @State private var busy = false
    @State private var error: String?
    @State private var question = ""
    @State private var answer: String?

    private var selected: MeetingRecord? { meetings.first { $0.id == selectedID } }

    var body: some View {
        SplitPane(leadingWidth: 280) {
            VStack(spacing: 0) {
                TextField("Search", text: $search, prompt: Text("Search all meetings…")).labelsHidden()
                    .textFieldStyle(.roundedBorder).padding(10)
                    .onSubmit { Task { hits = (try? await env.core?.meetings.search(search)) ?? [] } }
                List(selection: $selectedID) {
                    if !hits.isEmpty {
                        Section("Search results") {
                            ForEach(Array(hits.enumerated()), id: \.offset) { _, h in
                                VStack(alignment: .leading) {
                                    Text(h.0.title).font(.caption.weight(.semibold))
                                    Text(h.1.text).font(.caption).lineLimit(2)
                                }
                                .tag(h.0.id)
                            }
                        }
                    }
                    Section("Meetings") {
                        ForEach(meetings) { m in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(m.title).lineLimit(1)
                                Text("\(m.startedAt.formatted(date: .abbreviated, time: .shortened)) · \(m.kind == "import" ? "Recording" : m.mode.title)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .tag(m.id)
                        }
                    }
                }
                .listStyle(.inset)
                Button { showActions.toggle() } label: { Label("Outstanding actions", systemImage: "checklist") }
                    .buttonStyle(.borderless).padding(10).frame(maxWidth: .infinity, alignment: .leading)
            }
        } trailing: {
            VStack(alignment: .leading, spacing: 10) {
                if let error { ErrorBanner(message: error) { self.error = nil } }
                if showActions { actionRegister } else if let m = selected { detail(m) } else {
                    ContentUnavailableView("Meeting history", systemImage: "clock.arrow.circlepath",
                                           description: Text("Meetings and imported recordings appear here. Search transcripts, review decisions and action items, or ask about past meetings."))
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .navigationTitle("Meeting History")
        .task { await load() }
        .onChange(of: selectedID) { showActions = false; Task { await loadDetail() } }
    }

    private func load() async {
        meetings = (try? await env.core?.meetings.list()) ?? []
    }

    private func loadDetail() async {
        guard let id = selectedID, let core = env.core else { return }
        entries = (try? await core.meetings.entries(in: id)) ?? []
        summary = try? await core.meetings.summary(for: id)
        answer = nil
    }

    @ViewBuilder
    private func detail(_ m: MeetingRecord) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(m.title).font(.title2.weight(.semibold))
                Text("\(m.startedAt.formatted(date: .long, time: .shortened)) · \(entries.count) lines · consent \(m.consentConfirmed ? "confirmed" : "not recorded")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(summary == nil ? "Summarise" : "Re-summarise") { summarise(m) }.disabled(busy || entries.isEmpty)
            Menu {
                ForEach(ReportTemplate.allCases.filter(\.needsMeeting)) { t in
                    Menu(t.title) { ForEach(ReportFormat.allCases) { f in Button(f.title) { export(m, t, f) } } }
                }
            } label: { Label("Export", systemImage: "square.and.arrow.up") }
            Button(role: .destructive) {
                Task {
                    try? await env.meetingKnowledgeStore()?.deleteMeetingKnowledge(m.id)
                    try? await env.core?.meetings.delete(m.id)
                    try? await env.core?.audit.record(action: "meeting.deleted", detail: m.id.uuidString)
                    selectedID = nil
                    await load()
                }
            } label: { Image(systemName: "trash") }
        }
        if busy { HStack { ProgressView().controlSize(.small); Text("Working…").font(.caption) } }
        HStack {
            TextField("Ask about this meeting, e.g. what did we decide about the mobile banking upgrade?", text: $question)
                .textFieldStyle(.roundedBorder).onSubmit { ask(m) }
            Button("Ask") { ask(m) }.disabled(question.isEmpty || busy)
        }
        if let answer { Text(answer).padding(10).frame(maxWidth: .infinity, alignment: .leading).background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8)) }
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let s = summary {
                    Card(title: "Summary — AI interpretation of the transcript", systemImage: "text.alignleft") {
                        Text(s.summary).textSelection(.enabled)
                        section("Decisions", s.decisions)
                        if !s.actionItems.isEmpty {
                            Text("Action items").font(.caption.weight(.semibold))
                            ForEach(s.actionItems, id: \.task) { a in Text("• \(a.task) — \(a.owner) — \(a.deadline)").font(.callout) }
                        }
                        section("Risks", s.risks)
                        section("Problems", s.problems)
                        section("Open questions", s.openQuestions)
                    }
                }
                ForEach(entries) { TranscriptRow(entry: $0) }
            }
        }
    }

    @ViewBuilder
    private func section(_ title: String, _ items: [String]) -> some View {
        if !items.isEmpty {
            Text(title).font(.caption.weight(.semibold))
            ForEach(items, id: \.self) { Text("• \($0)").font(.callout) }
        }
    }

    private var actionRegister: some View {
        VStack(alignment: .leading) {
            Text("Outstanding actions across meetings").font(.title2.weight(.semibold))
            Table(actions.map { ActionRow(meeting: $0.0.title, date: $0.0.startedAt, item: $0.1) }) {
                TableColumn("Task") { Text($0.item.task) }
                TableColumn("Owner") { Text($0.item.owner) }.width(140)
                TableColumn("Deadline") { Text($0.item.deadline) }.width(110)
                TableColumn("Meeting") { Text($0.meeting) }
                TableColumn("Date") { Text($0.date, format: .dateTime.day().month()) }.width(70)
            }
            Text("Only meetings that have been summarised are included.").font(.caption).foregroundStyle(.secondary)
        }
        .task { actions = (try? await env.core?.meetings.outstandingActions()) ?? [] }
    }

    private struct ActionRow: Identifiable {
        let id = UUID()
        let meeting: String
        let date: Date
        let item: ActionItem
    }

    private func summarise(_ m: MeetingRecord) {
        guard let model = env.reasoningModel, let core = env.core else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let s = try await MeetingSummarizer(client: env.ollama, model: model.name, thinking: env.thinkingFlag(for: model)).summarize(entries, title: m.title)
                try await core.meetings.saveSummary(s, for: m.id)
                summary = s
            } catch { self.error = error.localizedDescription }
        }
    }

    private func ask(_ m: MeetingRecord) {
        guard let assistant = env.makeMeetingAssistant(), !question.isEmpty else { return }
        busy = true
        let q = question
        Task {
            defer { busy = false }
            do {
                // Include related passages from other meetings via full-text search.
                let related = (try? await env.core?.meetings.search(q, limit: 8))?.filter { $0.0.id != m.id }
                    .map { "[\($0.0.title), \($0.0.startedAt.formatted(date: .abbreviated, time: .omitted))] \($0.1.text)" }.joined(separator: "\n")
                answer = try await assistant.answer(question: q, askedBy: .you, transcript: entries, knowledge: related?.isEmpty == false ? "Other meetings:\n\(related!)" : nil).text
            } catch { self.error = error.localizedDescription }
        }
    }

    private func export(_ m: MeetingRecord, _ t: ReportTemplate, _ f: ReportFormat) {
        guard let core = env.core else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                var content = ReportContent()
                content.meeting = m
                content.transcript = entries
                if summary == nil, let model = env.reasoningModel {
                    summary = try await MeetingSummarizer(client: env.ollama, model: model.name, thinking: env.thinkingFlag(for: model)).summarize(entries, title: m.title)
                    if let s = summary { try await core.meetings.saveSummary(s, for: m.id) }
                }
                content.summary = summary
                let url = try await ReportBuilder(engine: env.analyticsEngine()).write(t, content: content, format: f, to: core.paths.url(.reports))
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch { self.error = error.localizedDescription }
        }
    }
}

struct ReportsView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var files: [URL] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Reports are created from **Meeting History** (summaries, minutes, decision registers) and **Business Intelligence** (problem analysis, root cause, KPI and recommendations reports) with the Export menu. Each report separates verified data from AI interpretation and lists its sources.")
                .font(.callout)
            HStack {
                Button("Meeting History") { env.navigate(to: .meetingHistory) }
                Button("Business Intelligence") { env.navigate(to: .businessIntelligence) }
                Spacer()
                Button("Show folder") { if let d = env.core?.paths.url(.reports) { NSWorkspace.shared.open(d) } }
            }
            if files.isEmpty {
                ContentUnavailableView("No reports yet", systemImage: "doc.richtext",
                                       description: Text("Export a report from Meeting History or Business Intelligence and it will be listed here."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
            Table(files.map { ReportFile(url: $0) }) {
                TableColumn("Report") { f in Button(f.url.lastPathComponent) { NSWorkspace.shared.open(f.url) }.buttonStyle(.link) }
                TableColumn("Type") { Text($0.url.pathExtension.uppercased()) }.width(60)
                TableColumn("Created") { Text($0.date, format: .dateTime.day().month().hour().minute()) }.width(130)
            }
            }
        }
        .padding(20)
        .navigationTitle("Reports")
        .task { load() }
    }

    private struct ReportFile: Identifiable {
        let url: URL
        var id: String { url.path }
        var date: Date { (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
    }

    private func load() {
        guard let core = env.core else { return }
        let dirs = [core.paths.url(.reports), core.paths.url(.presentations)]
        files = dirs.flatMap { (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] }
            .filter { !$0.lastPathComponent.hasPrefix(".") }
            .sorted { ReportFile(url: $0).date > ReportFile(url: $1).date }
    }
}

struct MeetingsView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var link = ""
    @State private var naming = false
    @State private var newName = ""

    static func isTeamsLink(_ s: String) -> Bool {
        guard let host = URL(string: s.trimmingCharacters(in: .whitespaces))?.host else { return false }
        return host.contains("teams.microsoft.com") || host.contains("teams.live.com")
    }

    private func persist(_ update: (inout AppSettings.MeetingLinks) -> Void) {
        var s = env.settings
        update(&s.meetingLinks)
        guard s != env.settings else { return }
        Task { try? await env.updateSettings(s) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Card(title: "Join a meeting with MeetMind", systemImage: "person.wave.2") {
                    Text("1. Open the meeting in Teams (app or browser). 2. In Live AI Agent, choose the Teams/browser audio, confirm participants were informed, and click Start listening. 3. To let participants see and hear MeetMind, share its window with “Include computer sound”.")
                        .font(.callout)
                    HStack {
                        TextField("Link", text: $link, prompt: Text("Paste a Teams meeting link")).labelsHidden().textFieldStyle(.roundedBorder)
                        Button("Save…") { newName = ""; naming = true }
                            .disabled(!Self.isTeamsLink(link) || env.settings.meetingLinks.saved.contains { $0.url == link.trimmingCharacters(in: .whitespaces) })
                        Button("Open meeting") { if Self.isTeamsLink(link), let u = URL(string: link.trimmingCharacters(in: .whitespaces)) { NSWorkspace.shared.open(u) } }
                            .disabled(!Self.isTeamsLink(link))
                        Button("Go to Live AI Agent") { env.navigate(to: .liveAgent) }.buttonStyle(.borderedProminent)
                    }
                    Text("The last link is remembered on this Mac. Saved links include the meeting passcode and stay in MeetMind's local database only.")
                        .font(.caption).foregroundStyle(.secondary)
                    if !env.settings.meetingLinks.saved.isEmpty {
                        Divider()
                        Text("Saved meetings").font(.headline)
                        ForEach(env.settings.meetingLinks.saved) { m in
                            HStack {
                                Image(systemName: "video").foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(m.name)
                                    Text(m.url).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                }
                                Spacer()
                                Button("Use") { link = m.url }.buttonStyle(.link)
                                Button("Open") { if let u = URL(string: m.url) { NSWorkspace.shared.open(u) } }.buttonStyle(.link)
                                Button(role: .destructive) { persist { $0.saved.removeAll { $0.id == m.id } } } label: { Image(systemName: "trash") }
                                    .buttonStyle(.borderless).help("Delete this saved link")
                            }
                        }
                    }
                }
                ActivationCard()
                GuestJoinCard(link: $link)
                    .onAppear { if link.isEmpty { link = env.settings.meetingLinks.lastLink } }
                    .onChange(of: link) {
                        let trimmed = link.trimmingCharacters(in: .whitespaces)
                        if Self.isTeamsLink(trimmed) || trimmed.isEmpty { persist { $0.lastLink = trimmed } }
                    }
                    .alert("Save meeting link", isPresented: $naming) {
                        TextField("Name, e.g. Weekly ops review", text: $newName)
                        Button("Save") {
                            let name = newName.trimmingCharacters(in: .whitespaces)
                            let url = link.trimmingCharacters(in: .whitespaces)
                            persist { $0.saved.insert(.init(name: name.isEmpty ? "Teams meeting" : name, url: url), at: 0) }
                        }
                        Button("Cancel", role: .cancel) {}
                    }
                Card(title: "Microsoft Teams integration status", systemImage: "checklist") {
                    statusRow("Local meeting companion (audio capture, transcription, answers, voice)", true, "Available now")
                    statusRow("Screen-share presentation of findings", true, "Available now: Business Intelligence → Present")
                    statusRow("Outlook calendar discovery (Microsoft Graph)", false, "Needs an Entra ID app registration (Calendars.Read, OnlineMeetings.Read)")
                    statusRow("Join as a guest participant (own name and voice in the call)", AudioDevices.virtualCable() != nil,
                              AudioDevices.virtualCable() != nil ? "Ready: see “Join the call as a participant”" : "Needs the free BlackHole virtual audio cable")
                    statusRow("Join as a bot participant, receive and send meeting media", false, "Needs Azure Bot + Windows Server media bridge (C#/.NET), admin consent for Calls.* permissions")
                    statusRow("Publish to the Teams meeting stage", false, "Needs a Teams meeting app (manifest + HTTPS-hosted page)")
                    Text("See TECHNICAL_REQUIREMENTS.md §4 for the exact Microsoft prerequisites.").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(24)
            .frame(maxWidth: 900, alignment: .leading)
        }
        .navigationTitle("Meetings")
    }

    private func statusRow(_ title: String, _ available: Bool, _ detail: String) -> some View {
        HStack(alignment: .top) {
            Image(systemName: available ? "checkmark.circle.fill" : "lock.circle").foregroundStyle(available ? .green : .orange)
            VStack(alignment: .leading) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}


/// Step-by-step guest join: MeetMind appears in the call as its own participant.
private struct GuestJoinCard: View {
    @Environment(AppEnvironment.self) private var env
    @Binding var link: String
    @State private var cable = AudioDevices.virtualCable()
    @State private var listenCable = AudioDevices.listeningCable()
    static let installListenCommand = "brew install --cask blackhole-16ch"
    @State private var copied: String?
    private var guestName: String { env.guestDisplayName }
    static let installCommand = "brew install --cask blackhole-2ch"

    var body: some View {
        Card(title: "Join the call as a participant", systemImage: "person.crop.circle.badge.plus") {
            Text("MeetMind joins as a guest named “\(guestName)” in a private browser window. Its voice reaches the call through a virtual audio cable, so everyone hears it as a participant. It waits in the lobby like any guest.")
                .font(.callout).foregroundStyle(.secondary)
            step(1, "Virtual audio cable", done: cable != nil) {
                if let cable {
                    Text("Detected: \(cable.name)").font(.callout)
                } else {
                    Text("Install the free BlackHole driver once. In Terminal, run the command below (it asks for your Mac password), then click Check again.").font(.callout)
                    HStack {
                        Text(Self.installCommand).font(.callout.monospaced()).textSelection(.enabled)
                            .padding(6).background(.background.secondary, in: RoundedRectangle(cornerRadius: 6))
                        copyButton(Self.installCommand)
                        Button("Open Terminal") { NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")) }
                        Button("Check again") { cable = AudioDevices.virtualCable() }
                    }
                }
            }
            step(2, "Optional: second cable for cleaner listening", done: listenCable != nil) {
                if let listenCable {
                    Text("Detected: \(listenCable.name). MeetMind hears the call through it, without its own voice.").font(.callout)
                } else {
                    Text("Not required. BlackHole 16ch lets MeetMind hear the call without its own voice. Install it, then restart your Mac.").font(.callout)
                    HStack {
                        Text(Self.installListenCommand).font(.callout.monospaced()).textSelection(.enabled)
                            .padding(6).background(.background.secondary, in: RoundedRectangle(cornerRadius: 6))
                        copyButton(Self.installListenCommand)
                        Button("Check again") { listenCable = AudioDevices.listeningCable() }
                    }
                }
            }
            step(3, "Open MeetMind's guest window", done: false) {
                HStack {
                    TextField("Teams meeting link", text: $link, prompt: Text("Paste the Teams meeting link")).labelsHidden().textFieldStyle(.roundedBorder)
                    Button("Open guest window") { openGuestWindow() }.disabled(meetingURL == nil)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("In that window:").font(.callout.weight(.medium))
                    HStack(spacing: 6) {
                        Text("• Choose “Continue on this browser”, then enter the name “\(guestName)”")
                        copyButton(guestName)
                    }
                    Text("• Allow the microphone, open Device settings and choose **\(cable?.name ?? "BlackHole 2ch")** as the microphone. Turn the camera off.")
                    if let listenCable {
                        Text("• Set the **speaker** to **\(listenCable.name)** (MeetMind listens there; you won't hear the meeting twice). Do **not** mute the tab.")
                    } else {
                        Text("• Join. After you admit it from the lobby, mute that browser tab (right-click the tab → Mute site) so you don't hear the meeting twice.")
                    }
                    Text("• Make sure MeetMind's microphone is **unmuted** in the call.")
                }
                .font(.callout)
            }
            step(4, "Start MeetMind in the call", done: false) {
                Text("MeetMind listens through your own Teams window and speaks through the guest participant. Say “MeetMind, …” in the call to ask it something.")
                    .font(.callout)
                Button {
                    env.guestJoinRequested = true
                    env.navigate(to: .liveAgent)
                } label: { Label("Set up the session in Live AI Agent", systemImage: "arrow.right.circle.fill") }
                .buttonStyle(.borderedProminent)
                .disabled(cable == nil)
            }
        }
    }

    private var meetingURL: URL? {
        guard let u = URL(string: link.trimmingCharacters(in: .whitespaces)), u.host?.contains("teams.microsoft.com") == true || u.host?.contains("teams.live.com") == true else { return nil }
        return u
    }

    private func openGuestWindow() {
        guard let url = meetingURL else { return }
        let chrome = URL(fileURLWithPath: "/Applications/Google Chrome.app")
        if FileManager.default.fileExists(atPath: chrome.path) {
            // A private window, so MeetMind joins as a guest rather than signed in as you.
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            p.arguments = ["-na", "Google Chrome", "--args", "--incognito", "--new-window", url.absoluteString]
            try? p.run()
        } else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
            copied = "link"
            NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/Safari.app"))
        }
    }

    private func copyButton(_ text: String) -> some View {
        Button(copied == text ? "Copied" : "Copy") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = text
        }
        .buttonStyle(.link)
    }

    @ViewBuilder
    private func step<Content: View>(_ n: Int, _ title: String, done: Bool, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: done ? "checkmark.circle.fill" : "\(n).circle")
                .font(.title3).foregroundStyle(done ? .green : .accentColor)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.headline)
                content()
            }
        }
        .padding(.vertical, 4)
    }
}


/// One-action activation and global shortcuts.
private struct ActivationCard: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        Card(title: "Join with MeetMind (one action)", systemImage: "bolt.fill") {
            Text("Press \(env.settings.shortcuts.activate.display) during a meeting. MeetMind finds the meeting (calendar, copied link, Teams window or saved link), starts transcription, screen observation and knowledge collection with your saved settings, and stays silent until someone addresses it.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Button { Task { await env.activator.activate(env) } } label: { Label("Join with MeetMind now", systemImage: "bolt.fill") }
                    .buttonStyle(.borderedProminent)
            }
            Toggle("Join as the visible guest “MeetMind AI (AI Assistant)” (needs BlackHole)", isOn: binding(\.activation.joinAsGuest))
            Toggle("Also play MeetMind's voice on this Mac (guest mode)", isOn: binding(\.activation.alsoPlayOnThisMac))
                .help("Hear MeetMind on your speakers too. If the guest is in the call you may hear it twice.")
            Toggle("Watch the shared screen", isOn: binding(\.activation.watchScreen))
            Toggle("Use my microphone", isOn: binding(\.activation.captureMicrophone))
            Toggle("Find meetings in my calendar", isOn: binding(\.activation.useCalendar))
            Divider()
            Text("Global shortcuts").font(.headline)
            shortcutRow("Activate MeetMind", \.shortcuts.activate)
            shortcutRow("Ask MeetMind", \.shortcuts.ask)
            shortcutRow("Silent observation on/off", \.shortcuts.toggleSilent)
            shortcutRow("Stop speaking", \.shortcuts.stopSpeech)
            if !HotKeyCenter.shared.failures.isEmpty {
                Text("Could not register: \(HotKeyCenter.shared.failures.joined(separator: ", ")). Another app or macOS uses it; choose a different key.")
                    .font(.caption).foregroundStyle(.orange)
            }
            Text("⌥⌘Space is also Finder's “search window” shortcut; if it does nothing, pick another key or change it in System Settings → Keyboard → Shortcuts.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func binding(_ path: WritableKeyPath<AppSettings, Bool>) -> Binding<Bool> {
        Binding(get: { env.settings[keyPath: path] }, set: { v in
            var s = env.settings
            s[keyPath: path] = v
            Task { try? await env.updateSettings(s) }
        })
    }

    private func shortcutRow(_ title: String, _ path: WritableKeyPath<AppSettings, AppSettings.Shortcuts.Shortcut>) -> some View {
        HStack {
            Text(title)
            Spacer()
            Picker("", selection: Binding(get: { env.settings[keyPath: path].key }, set: { key in
                var s = env.settings
                s[keyPath: path].key = key
                Task { try? await env.updateSettings(s) }
            })) {
                ForEach(HotKeyCenter.keyCodes.keys.sorted { ($0.count, $0) < ($1.count, $1) }, id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden().frame(width: 90)
            Toggle("⌃", isOn: modifier(path, \.control)).toggleStyle(.button)
            Toggle("⌥", isOn: modifier(path, \.option)).toggleStyle(.button)
            Toggle("⇧", isOn: modifier(path, \.shift)).toggleStyle(.button)
            Toggle("⌘", isOn: modifier(path, \.command)).toggleStyle(.button)
        }
        .controlSize(.small)
    }

    private func modifier(_ path: WritableKeyPath<AppSettings, AppSettings.Shortcuts.Shortcut>, _ m: WritableKeyPath<AppSettings.Shortcuts.Shortcut, Bool>) -> Binding<Bool> {
        Binding(get: { env.settings[keyPath: path][keyPath: m] }, set: { v in
            var s = env.settings
            s[keyPath: path][keyPath: m] = v
            Task { try? await env.updateSettings(s) }
        })
    }
}
