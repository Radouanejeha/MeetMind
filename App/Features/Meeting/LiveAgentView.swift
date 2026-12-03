import AppKit
import MeetMindCore
import SwiftUI
import UniformTypeIdentifiers

/// Live AI Agent: the meeting workspace (listen, transcribe, answer) and the free-form chat.
struct LiveAgentView: View {
    enum Tab: String, CaseIterable { case meeting = "Meeting", chat = "Chat" }

    let assistant: AssistantViewModel
    let session: MeetingSession
    let core: CoreContainer
    @AppStorage("liveAgentTab") private var tab: Tab = .meeting

    var body: some View {
        Group {
            switch tab {
            case .meeting: MeetingWorkspaceView(session: session, core: core)
            case .chat: AssistantView(model: assistant)
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Mode", selection: $tab) {
                    ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(width: 200)
            }
        }
    }
}

struct MeetingWorkspaceView: View {
    @Environment(AppEnvironment.self) private var env
    let session: MeetingSession
    let core: CoreContainer

    @State private var options = MeetingOptions(title: "Teams meeting \(Date().formatted(date: .abbreviated, time: .shortened))")
    @State private var apps: [CapturableApp] = []
    @State private var screens: [ScreenSourceOption] = []
    @State private var watchScreen = true
    @State private var showOptions = false
    @State private var meetingLink = ""
    @State private var question = ""
    @State private var importing = false

    var body: some View {
        HSplitView {
            controlPanel.frame(minWidth: 240, idealWidth: 290, maxWidth: 340)
            VStack(spacing: 0) {
                statusBar
                transcript
                Divider()
                askBar
            }
            .frame(minWidth: 320)
            IntelligencePanelView().frame(minWidth: 270, idealWidth: 340, maxWidth: 460)
        }
        .navigationTitle("Live AI Agent")
        .task {
            apps = (try? await SystemAudioCapture.runningApps()) ?? []
            screens = (try? await ScreenSources.list()) ?? []
            if options.screenSource == nil, watchScreen { options.screenSource = .teams }
            options.listening = env.settings.listening
            if env.guestJoinRequested, let cable = AudioDevices.virtualCable() {
                env.guestJoinRequested = false
                options.voiceOutputDeviceUID = cable.id
                options.meetingAudioDeviceUID = AudioDevices.listeningCable()?.id
                options.title = "Teams meeting (MeetMind as guest) \(Date().formatted(date: .abbreviated, time: .shortened))"
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio, .mpeg4Audio, .mp3, .wav, .aiff]) { result in
            if case .success(let url) = result {
                Task {
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    await session.importRecording(url)
                }
            }
        }
    }

    // MARK: Left panel

    private var isRunning: Bool { session.isListening || { if case .starting = session.state { return true }; return false }() }

    private var controlPanel: some View {
        Form {
            Section("Meeting") {
                TextField("Title", text: $options.title, axis: .vertical).lineLimit(1...3).disabled(session.isBusy)
                HStack {
                    TextField("Link", text: $meetingLink, prompt: Text("Teams meeting link (optional)")).labelsHidden()
                    if !env.settings.meetingLinks.saved.isEmpty {
                        Menu {
                            ForEach(env.settings.meetingLinks.saved) { m in Button(m.name) { meetingLink = m.url; options.title = m.name } }
                        } label: { Image(systemName: "list.bullet") }
                        .menuStyle(.borderlessButton).fixedSize().help("Saved meetings")
                    }
                }
                .disabled(session.isBusy)
            }
            Section {
                if isRunning {
                    Button(role: .destructive) { Task { await session.stop() } } label: {
                        Label("End meeting", systemImage: "stop.circle.fill").frame(maxWidth: .infinity)
                    }
                    .controlSize(.large)
                    Text(runningSummary).font(.caption).foregroundStyle(.secondary)
                } else {
                    Button {
                        Task {
                            await env.activator.activate(env, consentConfirmed: true,
                                                         link: meetingLink.isEmpty ? nil : meetingLink, title: options.title)
                        }
                    } label: {
                        Label("Join with MeetMind", systemImage: "bolt.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(session.isBusy)
                    Button { talkToMeetMind() } label: { Label("Talk to \(env.agentName) (just me)", systemImage: "waveform.and.mic").frame(maxWidth: .infinity) }
                    Button { importing = true } label: { Label("Transcribe a recording…", systemImage: "waveform.badge.plus").frame(maxWidth: .infinity) }
                }
            } footer: {
                HStack(alignment: .top) {
                    FormNote("The agent stays silent until someone says “\(env.agentName), …”. Name, guest mode, microphone, voice and shortcuts are in Settings.")
                    Button("Settings") { env.navigate(to: .meetings) }.buttonStyle(.link).font(.caption)
                }
            }
            if !isRunning { MeetingMinutesSection() }
            if session.isListening {
                Section("Levels") {
                    LevelRow(label: "Meeting", level: session.levels[.meeting] ?? 0, active: session.activeSpeakers.contains(.meeting))
                    LevelRow(label: "You", level: session.levels[.microphone] ?? 0, active: session.activeSpeakers.contains(.microphone))
                }
            }
            Section {
                DisclosureGroup("Options for this meeting", isExpanded: $showOptions) {
                    advancedOptions
                }
            }
            .disabled(session.isBusy)
        }
        .formStyle(.grouped)
        .onAppear { if meetingLink.isEmpty { meetingLink = env.settings.meetingLinks.lastLink } }
    }

    private var runningSummary: String {
        var parts: [String] = []
        parts.append(session.options.isGuestParticipant ? "Guest participant in the call" : "Alongside Teams")
        if let mic = session.activeMicrophone { parts.append("mic: \(mic)") }
        parts.append(session.options.screenSource == nil ? "screen off" : "watching Teams")
        if session.options.listening.textOnlyResponses { parts.append("silent (text only)") }
        return parts.joined(separator: " · ")
    }

    /// Per-meeting overrides (defaults come from Settings).
    @ViewBuilder
    private var advancedOptions: some View {
        Group {
                Picker("Participation", selection: $options.mode) {
                    ForEach(ParticipationMode.allCases) { Text($0.title).tag($0) }
                }
                Text(options.mode.detail).font(.caption).foregroundStyle(.secondary)
                Toggle("Meeting audio", isOn: $options.captureMeetingAudio)
                Picker("Capture from", selection: $options.meetingAppBundleID) {
                    Text("All computer audio").tag(String?.none)
                    ForEach(apps) { Text($0.name).tag(Optional($0.bundleIdentifier)) }
                }
                .disabled(!options.captureMeetingAudio)
                Toggle("My microphone", isOn: $options.captureMicrophone)
                Toggle("Let people interrupt MeetMind", isOn: $options.interruptWhenSomeoneSpeaks)
                    .help("Off (default): MeetMind always finishes its answer. On: it stops when someone talks over it.")
                Toggle("Speak into the call as a guest participant", isOn: Binding(
                    get: { options.voiceOutputDeviceUID != nil },
                    set: {
                        options.voiceOutputDeviceUID = $0 ? AudioDevices.virtualCable()?.id : nil
                        options.meetingAudioDeviceUID = $0 ? AudioDevices.listeningCable()?.id : nil
                    }))
                    .disabled(AudioDevices.virtualCable() == nil)
                    .help(AudioDevices.virtualCable() == nil
                          ? "Needs the BlackHole virtual audio cable. See Meetings → Join the call as a participant."
                          : "MeetMind's voice goes to \(AudioDevices.virtualCable()?.name ?? "the virtual cable"), the microphone of its guest window in Teams.")
                if options.voiceOutputDeviceUID != nil {
                    if let listen = options.meetingAudioDeviceUID.flatMap({ uid in AudioDevices.inputDevices().first { $0.id == uid } }) {
                        Label("Hearing the call from \(listen.name) (without MeetMind's own voice)", systemImage: "checkmark.circle")
                            .font(.caption).foregroundStyle(.green)
                    }
                    Toggle("Also play MeetMind's voice on this Mac", isOn: $options.alsoPlayOnThisMac)
                        .help("Useful to check the voice. In a call you would then hear it twice (here and through Teams).")
                }
                Toggle("Watch the Teams screen", isOn: Binding(get: { options.screenSource != nil }, set: { on in
                    watchScreen = on
                    options.screenSource = on ? .teams : nil
                }))
                if options.screenSource != nil {
                    Picker("Teams window", selection: Binding(get: { options.screenSource }, set: { options.screenSource = $0 })) {
                        ForEach(screens) { Text($0.title).tag(Optional($0.source)) }
                    }
                    Button("Refresh windows") { Task { screens = (try? await ScreenSources.list()) ?? [] } }.buttonStyle(.link).font(.caption)
                }
                Button { env.clearDetectedProblems(); var o = options; o.consentConfirmed = true; Task { await session.start(o) } } label: {
                    Label("Start with these options", systemImage: "ear").frame(maxWidth: .infinity)
                }
                .disabled(session.isBusy || options.title.isEmpty)
                .help("Starts without automatic meeting detection, using exactly the options above.")
        }
    }

    // MARK: Centre

    private var statusBar: some View {
        HStack(spacing: 10) {
            switch session.state {
            case .idle:
                Label("Not listening", systemImage: "ear.trianglebadge.exclamationmark").foregroundStyle(.secondary)
            case .starting(let message):
                ProgressView().controlSize(.small)
                Text(message)
            case .listening:
                Image(systemName: "record.circle").foregroundStyle(.red).symbolEffect(.pulse)
                Text(turnStatus).fontWeight(.medium)
            case .stopping:
                ProgressView().controlSize(.small)
                Text("Finishing transcription…")
            case .importing(let progress):
                ProgressView(value: progress).frame(width: 120)
                Text("Transcribing recording \(Int(progress * 100))%")
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).lineLimit(3)
                if message.contains("Screen") {
                    Button("Open Privacy Settings") { NSWorkspace.shared.open(AudioPermission.screenRecordingSettingsURL) }
                } else if message.contains("Microphone") {
                    Button("Open Privacy Settings") { NSWorkspace.shared.open(AudioPermission.microphoneSettingsURL) }
                }
            }
            Spacer()
            if session.isListening {
                Text("AI participant").font(.caption.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.red.opacity(0.15), in: Capsule()).foregroundStyle(.red)
            }
        }
        .font(.callout)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.bar)
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if session.entries.isEmpty {
                        ContentUnavailableView("No transcript yet", systemImage: "text.bubble",
                                               description: Text("Start listening, or transcribe a recording. Everything said in the meeting appears here."))
                            .padding(.top, 60)
                    }
                    ForEach(session.entries) { entry in
                        TranscriptRow(entry: entry)
                    }
                    if let hint = session.wakeWordHint {
                        Label(hint, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary)
                    }
                    if session.awaitingQuestion {
                        Label("MeetMind is waiting for the question…", systemImage: "ear").font(.callout).foregroundStyle(.tint)
                    }
                    if session.isAnswering {
                        HStack { ProgressView().controlSize(.small); Text("MeetMind is preparing an answer…").foregroundStyle(.secondary) }
                    }
                    if session.pendingSegments > 0 {
                        Text("Transcribing \(session.pendingSegments) segment\(session.pendingSegments == 1 ? "" : "s")…")
                            .font(.caption).foregroundStyle(.tertiary)
                    }
                    ForEach(Array(session.notices.suffix(3).enumerated()), id: \.offset) { _, notice in
                        ErrorBanner(message: notice)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(16)
            }
            .onChange(of: session.entries.count) { withAnimation { proxy.scrollTo("end", anchor: .bottom) } }
        }
    }

    private var askBar: some View {
        HStack(spacing: 10) {
            TextField("Ask \(env.agentName) about this meeting…", text: $question)
                .textFieldStyle(.roundedBorder)
                .onSubmit(ask)
            Button("Ask", action: ask)
                .buttonStyle(.borderedProminent)
                .disabled(question.trimmingCharacters(in: .whitespaces).isEmpty || session.isAnswering)
            if env.speech.isActive {
                Button { env.speech.stop() } label: { Label("Stop speaking", systemImage: "speaker.slash.fill") }
                    .keyboardShortcut(.escape, modifiers: [])
            }
        }
        .padding(12)
    }

    private func talkToMeetMind() {
        env.warmUpReasoningModel()
        var solo = options
        solo.title = "Conversation \(Date().formatted(date: .abbreviated, time: .shortened))"
        solo.captureMeetingAudio = false
        solo.captureMicrophone = true
        solo.mode = .interactive
        solo.consentConfirmed = true // only the operator is recorded
        solo.listening = env.settings.listening
        solo.listening.requireWakeWord = false
        Task {
            solo.vocabulary = await env.knowledgeVocabulary()
            await session.start(solo)
        }
    }

    private func ask() {
        // A typed question is an explicit request: answer aloud too, unless voice answers are off or Silent mode is on.
        session.ask(question, speak: session.options.listening.mayVoiceAnswers && session.options.mode != .listenOnly)
        question = ""
    }

    private var turnStatus: String {
        if env.speech.isActive { return options.interruptWhenSomeoneSpeaks ? "MeetMind is speaking — talk to interrupt" : "MeetMind is speaking" }
        if session.isAnswering { return "Thinking…" }
        if session.holdingTurn { return "Waiting for you to finish your sentence…" }
        if session.activeSpeakers.contains(.microphone) { return "Listening to you…" }
        if session.activeSpeakers.contains(.meeting) { return "Listening to the meeting…" }
        if !session.options.listening.requireWakeWord { return "Listening — just speak" }
        if session.followUpOpen { return "Listening — ask a follow-up without saying “\(env.agentName)”" }
        return "Listening — say “\(env.agentName), …” to ask a question"
    }

    // MARK: Right panel

    private var insightsPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Card(title: "Agent", systemImage: "person.wave.2") {
                    KeyValueRow(key: "Model", value: env.reasoningModel?.name ?? "—")
                    KeyValueRow(key: "Voice", value: env.activeVoiceDescription)
                    if session.isListening {
                        Button { session.testVoice() } label: {
                            Label(session.options.isGuestParticipant ? "Test voice in the call" : "Test voice", systemImage: "speaker.wave.2")
                        }
                        .disabled(env.speech.isActive)
                    }
                    if let output = session.voiceOutputName {
                        KeyValueRow(key: "Speaking into the call via", value: output)
                        Text("You hear MeetMind through Teams, from the “MeetMind AI (AI Assistant)” participant. Its microphone must be BlackHole 2ch and unmuted.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if session.isListening {
                        KeyValueRow(key: "Speaking on", value: "This Mac's speakers")
                    }
                    if options.mode == .listenOnly {
                        Text("Listen only: MeetMind will not speak.").font(.caption).foregroundStyle(.secondary)
                    }
                    switch env.speech.state {
                    case .idle: EmptyView()
                    case .preparing: Label("Preparing speech…", systemImage: "waveform").font(.caption)
                    case .speaking: Label("Speaking (Esc to stop)", systemImage: "waveform").font(.caption).foregroundStyle(.tint)
                    }
                }
                Card(title: "Session", systemImage: "chart.bar") {
                    KeyValueRow(key: "Transcript lines", value: "\(session.entries.filter { $0.source != .agent }.count)")
                    KeyValueRow(key: "Agent answers", value: "\(session.entries.filter { $0.source == .agent }.count)")
                    if let mic = session.activeMicrophone { KeyValueRow(key: "Microphone", value: mic) }
                    if session.isListening {
                        KeyValueRow(key: "Mic mode", value: AudioDevices.activeMicrophoneMode.rawValue)
                        Button("Voice Isolation…") { AudioDevices.showMicrophoneModePicker() }.buttonStyle(.link).font(.caption)
                    }
                    if session.echoSuppressed > 0 { KeyValueRow(key: "Echo segments removed", value: "\(session.echoSuppressed)") }
                    if let ms = session.lastTranscriptionLatencyMs {
                        KeyValueRow(key: "Transcription latency", value: "\(Int(ms)) ms")
                    }
                    if let started = session.meeting?.startedAt, session.isListening {
                        KeyValueRow(key: "Started", value: started.formatted(date: .omitted, time: .shortened))
                    }
                }
                if options.mode == .analyst || !env.detectedProblems.isEmpty {
                    Card(title: "Detected problems", systemImage: "exclamationmark.magnifyingglass") {
                        if env.detectedProblems.isEmpty {
                            Text("Business problems mentioned in the discussion will appear here.").font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(env.detectedProblems) { p in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(p.description).font(.callout.weight(.medium))
                                if !p.kpis.isEmpty { Text("KPIs: \(p.kpis.joined(separator: ", "))").font(.caption) }
                                if !p.missingInformation.isEmpty { Text("Needed: \(p.missingInformation.joined(separator: ", "))").font(.caption).foregroundStyle(.secondary) }
                                Button("Investigate with data") {
                                    env.pendingProblem = p.description
                                    env.navigate(to: .businessIntelligence)
                                }
                                .buttonStyle(.link).font(.caption)
                            }
                        }
                    }
                }
                if !session.isListening, let meeting = session.meeting, !session.entries.isEmpty {
                    Card(title: "After the meeting", systemImage: "doc.text") {
                        Text("“\(meeting.title)” is saved in Meeting History.").font(.callout)
                        Button("Open in Meeting History") { env.navigate(to: .meetingHistory) }.buttonStyle(.link)
                    }
                }
                Card(title: "How to address MeetMind", systemImage: "questionmark.bubble") {
                    Text("Say “\(env.agentName), what were the main risks raised?” or say “\(env.agentName)” and then ask the question within ten seconds.")
                        .font(.callout)
                    Text("To let participants hear the answers, share this window in Teams with “Include computer sound”.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(12)
        }
    }
}

private struct LevelRow: View {
    let label: String
    let level: Float
    let active: Bool

    var body: some View {
        HStack {
            Text(label).frame(width: 60, alignment: .leading)
            ProgressView(value: Double(min(1, level * 8))).tint(active ? .green : .secondary)
            Image(systemName: active ? "waveform" : "waveform.slash").foregroundStyle(active ? .green : .secondary)
        }
        .font(.caption)
    }
}

struct TranscriptRow: View {
    let entry: TranscriptEntry

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text(String(format: "%02d:%02d", Int(entry.offset) / 60, Int(entry.offset) % 60))
                .font(.caption.monospacedDigit()).foregroundStyle(.tertiary).frame(width: 40, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.source.label).font(.caption.weight(.semibold)).foregroundStyle(color)
                Text(entry.text).textSelection(.enabled)
            }
            .padding(entry.source == .agent ? 10 : 0)
            .background(entry.source == .agent ? AnyShapeStyle(Color.accentColor.opacity(0.12)) : AnyShapeStyle(.clear),
                        in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private var color: Color {
        switch entry.source {
        case .you: .blue
        case .meeting: .purple
        case .agent: .accentColor
        case .file: .secondary
        case .screen: .orange
        }
    }
}
