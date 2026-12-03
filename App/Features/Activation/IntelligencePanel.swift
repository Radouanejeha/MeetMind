import AppKit
import MeetMindCore
import SwiftUI

/// MeetMind intelligence sidebar shown in the main window (Live AI Agent).
struct IntelligencePanelView: View {
    enum Tab: String, CaseIterable {
        case status = "Status", live = "Live", screen = "Screen", insights = "Insights", knowledge = "Knowledge", ask = "Ask"
        var systemImage: String {
            switch self {
            case .status: "info.circle"
            case .live: "text.bubble"
            case .screen: "rectangle.on.rectangle"
            case .insights: "lightbulb"
            case .knowledge: "books.vertical"
            case .ask: "questionmark.bubble"
            }
        }
    }
    /// The transcript is already in the centre of the main window.
    static let shown: [Tab] = [.ask, .status, .screen, .insights, .knowledge]

    @Environment(AppEnvironment.self) private var env
    @Environment(\.openWindow) private var openWindow
    @State private var question = ""
    @State private var answer: MeetingAnswer?
    @State private var asking = false
    @State private var recording = false
    @FocusState private var askFocused: Bool

    var body: some View {
        @Bindable var env = env
        VStack(spacing: 0) {
            header
            // Text tabs when they fit, icons otherwise (never wider than the panel).
            ViewThatFits(in: .horizontal) {
                Picker("", selection: $env.panelTab) {
                    ForEach(Self.shown, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                Picker("", selection: $env.panelTab) {
                    ForEach(Self.shown, id: \.self) { Image(systemName: $0.systemImage).help($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden()
            }
            .padding(.horizontal, 10).padding(.bottom, 8)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    switch env.panelTab {
                    case .status: statusTab
                    case .live: liveTab
                    case .screen: screenTab
                    case .insights: insightsTab
                    case .knowledge: knowledgeTab
                    case .ask: askTab
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            controls
        }
        .frame(minHeight: 400)
    }

    // MARK: Header (G. Agent status)

    private var agentState: AgentState {
        if env.speech.isActive { return .speaking }
        guard let s = env.meetingSession else { return .idle }
        let base = s.agentState
        if base == .silentObserver, env.intelligence?.isIndexing == true { return .indexing }
        return base
    }

    private var stateColor: Color {
        switch agentState {
        case .silentObserver: .green
        case .speaking: .red
        case .questionDetected, .preparingResponse: .orange
        case .analyzing, .indexing: .blue
        case .listening: .teal
        case .idle: .secondary
        }
    }

    private var header: some View {
        HStack {
            Circle().fill(stateColor).frame(width: 10, height: 10)
            Text(agentState.rawValue).font(.headline.monospaced())
            Spacer()
            if env.speech.isActive {
                Button { env.speech.stop() } label: { Label("Stop", systemImage: "stop.fill") }.controlSize(.small).tint(.red)
            }
        }
        .padding(10)
    }

    // MARK: A. Meeting status

    @ViewBuilder
    private var statusTab: some View {
        if let s = env.meetingSession {
            if s.isListening, let m = s.meeting {
                KeyValueRow(key: "Meeting", value: m.title)
                KeyValueRow(key: "Started", value: m.startedAt.formatted(date: .omitted, time: .shortened))
                KeyValueRow(key: "Teams participation", value: s.options.isGuestParticipant ? "Guest participant (voice via \(s.voiceOutputName ?? "cable"))" : "Alongside Teams (not a visible participant)")
                KeyValueRow(key: "Microphone", value: s.activeMicrophone ?? (s.options.captureMicrophone ? "default" : "off"))
                KeyValueRow(key: "Meeting audio", value: s.options.meetingAudioDeviceUID != nil ? "guest speaker cable" : (s.options.meetingAppBundleID ?? "all computer audio"))
                KeyValueRow(key: "Screen observation", value: s.options.screenSource == nil ? "off" : "Teams window only (silent)")
                KeyValueRow(key: "Speaking policy", value: s.options.listening.textOnlyResponses ? "Silent — text answers only" : "Silent until addressed by name")
                if let a = env.activator.detected { KeyValueRow(key: "Detected from", value: a.source) }
            } else {
                Text("MeetMind is not active.").font(.callout)
                if env.activator.needsConsent {
                    Text("Confirm that participants know an AI assistant (MeetMind) will listen.").font(.caption).foregroundStyle(.orange)
                    Button("Participants are informed — start") { Task { await env.activator.activate(env, consentConfirmed: true) } }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button { Task { await env.activator.activate(env) } } label: {
                        Label("Join with MeetMind (\(env.settings.shortcuts.activate.display))", systemImage: "bolt.fill")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            if !env.activator.steps.isEmpty {
                Divider()
                ForEach(Array(env.activator.steps.enumerated()), id: \.offset) { _, step in
                    Label(step.name, systemImage: step.ok == nil ? "circle.dotted" : (step.ok! ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"))
                        .font(.caption).foregroundStyle(step.ok == false ? .orange : .primary)
                }
            }
            if let e = env.activator.lastError { ErrorBanner(message: e) }
            if case .failed(let m) = s.state { ErrorBanner(message: m) }
            ForEach(Array(s.notices.suffix(2).enumerated()), id: \.offset) { _, n in Text(n).font(.caption).foregroundStyle(.orange) }
        }
    }

    // MARK: B. Live conversation

    @ViewBuilder
    private var liveTab: some View {
        if let s = env.meetingSession {
            if let i = env.intelligence, !i.topics.isEmpty {
                Text("Topics").font(.caption.weight(.semibold))
                Text(i.topics.joined(separator: " · ")).font(.caption)
            }
            ForEach(s.entries.suffix(25)) { e in
                VStack(alignment: .leading, spacing: 1) {
                    Text(e.source.label).font(.caption2.weight(.semibold)).foregroundStyle(e.source == .agent ? Color.accentColor : .secondary)
                    Text(e.text).font(.caption).textSelection(.enabled)
                }
            }
            if s.entries.isEmpty { Text("The live transcript appears here.").font(.caption).foregroundStyle(.secondary) }
        }
    }

    // MARK: C. Teams screen (live)

    @ViewBuilder
    private var screenTab: some View {
        LiveTeamsScreen()
        HStack {
            if let title = env.teamsScreen.liveTitle {
                Label(title, systemImage: "dot.radiowaves.left.and.right").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button { openWindow(id: "teams-screen") } label: { Label("Open large window", systemImage: "arrow.up.left.and.arrow.down.right") }
                .controlSize(.small)
        }
        Text("Only the Teams window is shown and read. \(env.agentName) uses what is shared silently and describes it only when you ask, e.g. “\(env.agentName), what is on the screen?”")
            .font(.caption).foregroundStyle(.secondary)
    }

    // MARK: D. Business intelligence

    @ViewBuilder
    private var insightsTab: some View {
        if let i = env.intelligence {
            if i.findings.isEmpty && i.problems.isEmpty {
                Text("Business problems detected in the discussion or on screen are investigated silently here.").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(i.findings) { f in
                VStack(alignment: .leading, spacing: 4) {
                    Text(f.problem).font(.callout.weight(.semibold))
                    Text(f.status).font(.caption2).foregroundStyle(.secondary)
                    if !f.preliminary.isEmpty { Text(f.preliminary).font(.caption) }
                    section("Calculated (Python)", f.calculated.map(\.statement))
                    section("Hypotheses (not confirmed)", f.hypotheses)
                    section("Data needed", f.dataNeeded)
                    section("Earlier meetings", f.history.map(\.item.citation))
                }
                .padding(8).background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
            }
            section("Decisions so far", i.decisions)
            section("Action items (open)", i.actions)
        }
    }

    // MARK: E. Knowledge

    @ViewBuilder
    private var knowledgeTab: some View {
        if let i = env.intelligence {
            KeyValueRow(key: "Indexed this meeting", value: "\(i.indexedCount) items")
            KeyValueRow(key: "Queue", value: i.isIndexing ? "\(i.queuedJobs + (i.isWorking ? 1 : 0)) job(s) — \(i.status)" : "idle")
            section("Related earlier meetings", i.historyForMeeting.map(\.item.citation))
            if let c = i.consolidated {
                Text("Meeting consolidated").font(.caption.weight(.semibold))
                Text(c.summary).font(.caption)
            }
            if let e = i.lastError { Text(e).font(.caption2).foregroundStyle(.orange) }
        }
    }

    // MARK: F. Ask MeetMind

    @ViewBuilder
    private var askTab: some View {
        TextField("Ask \(env.agentName)…", text: $question, axis: .vertical)
            .lineLimit(1...4).textFieldStyle(.roundedBorder).focused($askFocused)
            .onSubmit { ask(speak: false) }
            .onAppear { askFocused = true }
        ViewThatFits(in: .horizontal) {
            askButtons(iconsOnly: false)
            askButtons(iconsOnly: true)
        }
        if asking { HStack { ProgressView().controlSize(.small); Text("Retrieving context and preparing the answer…").font(.caption) } }
        if let a = answer {
            Text(a.text).font(.callout).textSelection(.enabled).padding(8).background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            section("Sources", a.sources)
        }
        if let i = env.intelligence, i.asks.count > 1 {
            section("Earlier questions", i.asks.dropLast().reversed().map(\.question))
        }
    }

    private func askButtons(iconsOnly: Bool) -> some View {
        HStack {
            Button { ask(speak: false) } label: { Label("Show answer", systemImage: "text.bubble") }
                .disabled(question.isEmpty || asking).help("Show the answer")
            Button { ask(speak: true) } label: { Label("Speak answer", systemImage: "speaker.wave.2") }
                .disabled(question.isEmpty || asking).help("Show and speak the answer")
            Spacer(minLength: 4)
            Button { voiceQuestion() } label: { Image(systemName: recording ? "mic.fill" : "mic") }
                .help("Ask by voice").disabled(recording || asking)
        }
        .labelStyle(iconsOnly ? AnyLabelStyle(.iconOnly) : AnyLabelStyle(.titleAndIcon))
        .fixedSize(horizontal: !iconsOnly, vertical: false)
    }

    private func ask(speak: Bool) {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        asking = true
        Task {
            defer { asking = false }
            do {
                answer = try await env.askMeetMind(q, speak: speak)
                question = ""
            } catch {
                answer = MeetingAnswer(text: error.localizedDescription)
            }
        }
    }

    private func voiceQuestion() {
        recording = true
        Task {
            defer { recording = false }
            if let text = await env.recordVoiceQuestion() { question = text; ask(speak: false) }
        }
    }

    // MARK: Controls

    private var controls: some View {
        HStack(spacing: 8) {
            if env.meetingSession?.isListening == true {
                Button(role: .destructive) { Task { await env.meetingSession?.stop() } } label: { Label("End", systemImage: "stop.circle") }
                Toggle("Silent", isOn: Binding(get: { env.meetingSession?.options.listening.textOnlyResponses ?? false }, set: { env.setSilent($0) }))
                    .toggleStyle(.button).help("Silent observation: never speak, answers as text only (\(env.settings.shortcuts.toggleSilent.display))")
            }
            Spacer()
            Button { env.panelTab = .ask } label: { Image(systemName: "questionmark.bubble") }.help("Ask (\(env.settings.shortcuts.ask.display))")
            Button { env.speech.stop() } label: { Image(systemName: "speaker.slash") }.help("Stop speaking (\(env.settings.shortcuts.stopSpeech.display))")
        }
        .controlSize(.small)
        .padding(10)
    }

    @ViewBuilder
    private func section(_ title: String, _ items: [String]) -> some View {
        if !items.isEmpty {
            Text(title).font(.caption.weight(.semibold)).padding(.top, 2)
            ForEach(Array(items.enumerated()), id: \.offset) { _, t in Text("• \(t)").font(.caption).textSelection(.enabled) }
        }
    }
}
