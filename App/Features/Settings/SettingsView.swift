import AppKit
import MeetMindCore
import Observation
import SwiftUI

@MainActor
@Observable
final class SettingsViewModel {
    private let core: CoreContainer
    var draft = AppSettings()
    private(set) var saved = AppSettings()
    private(set) var statusMessage: String?
    private(set) var logLines: [String] = []
    private(set) var auditEntries: [AuditEntry] = []
    var errorMessage: String?

    init(core: CoreContainer) { self.core = core }

    var paths: AppPaths { core.paths }
    var hasChanges: Bool { draft != saved }
    var validationErrors: [String] { draft.validationErrors() }

    func load(from env: AppEnvironment) async {
        saved = env.settings
        draft = env.settings
        reloadLogs()
        auditEntries = (try? await core.audit.recent(limit: 50)) ?? []
    }

    func save(to env: AppEnvironment) async {
        guard validationErrors.isEmpty else { return }
        do {
            try await env.updateSettings(draft)
            saved = draft
            statusMessage = "Settings saved."
            auditEntries = (try? await core.audit.recent(limit: 50)) ?? []
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func revert() { draft = saved }

    func reloadLogs() {
        LogSystem.writer?.flush()
        logLines = LogSystem.writer?.tail(maxLines: 300) ?? []
    }

    func backup() async {
        do {
            let url = try await core.backupDatabase()
            statusMessage = "Backup created: \(url.lastPathComponent)"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func checkIntegrity() async {
        do {
            statusMessage = try await core.database.integrityCheck() ? "Database integrity check passed." : "Database integrity check FAILED."
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func reveal(_ folder: AppPaths.Folder) {
        NSWorkspace.shared.activateFileViewerSelecting([core.paths.url(folder)])
    }
}

enum SettingsTab: String, CaseIterable, Hashable {
    case agent, behaviour, meetings, voice, models, engine, privacy, storage, logs

    var title: String {
        switch self {
        case .agent: "Agent"
        case .behaviour: "Behaviour"
        case .meetings: "Meetings"
        case .voice: "Voice & Listening"
        case .models: "AI Models"
        case .engine: "AI Engine"
        case .privacy: "Privacy"
        case .storage: "Storage"
        case .logs: "Logs"
        }
    }

    var shortTitle: String {
        switch self {
        case .voice: "Voice"
        case .models: "Models"
        case .engine: "Engine"
        default: title
        }
    }

    var systemImage: String {
        switch self {
        case .agent: "person.text.rectangle"
        case .behaviour: "bubble.left.and.text.bubble.right"
        case .meetings: "person.2.wave.2"
        case .voice: "waveform"
        case .models: "square.stack.3d.up"
        case .engine: "cpu"
        case .privacy: "hand.raised"
        case .storage: "internaldrive"
        case .logs: "doc.text.magnifyingglass"
        }
    }
}

/// Settings sections across the top. Always visible at any window width (the system tab bar
/// hides everything behind "»" when the sections do not fit).
private struct SettingsTabBar: View {
    @Binding var selection: SettingsTab

    var body: some View {
        ViewThatFits(in: .horizontal) {
            bar(short: false, icons: true)
            bar(short: true, icons: true)
            bar(short: true, icons: false)
            ScrollView(.horizontal, showsIndicators: false) { bar(short: true, icons: true) }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func bar(short: Bool, icons: Bool) -> some View {
        HStack(spacing: 2) {
            ForEach(SettingsTab.allCases, id: \.self) { tab in
                Button { selection = tab } label: {
                    HStack(spacing: 5) {
                        if icons { Image(systemName: tab.systemImage) }
                        Text(short ? tab.shortTitle : tab.title).lineLimit(1).fixedSize()
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .foregroundStyle(selection == tab ? Color.primary : Color.secondary)
                    .background(selection == tab ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(tab.title)
            }
        }
        .padding(3)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
        .fixedSize(horizontal: true, vertical: false)
    }
}

struct SettingsView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var model: SettingsViewModel

    private let core: CoreContainer

    init(core: CoreContainer) {
        self.core = core
        _model = State(initialValue: SettingsViewModel(core: core))
    }

    var body: some View {
        @Bindable var env = env
        VStack(spacing: 0) {
            SettingsTabBar(selection: $env.settingsTab)
            Divider()
            Group {
                switch env.settingsTab {
                case .agent: agentForm
                case .behaviour: behaviourForm
                case .meetings: MeetingsView()
                case .voice: VoiceSettingsView(core: core)
                case .models: ModelsView(core: core)
                case .engine: aiForm
                case .privacy: privacyForm
                case .storage: storageForm
                case .logs: logsView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle("Settings")
        .safeAreaInset(edge: .bottom) {
            // These tabs share one Save/Revert; the others save their own changes.
            if [.agent, .behaviour, .engine, .privacy, .storage, .logs].contains(env.settingsTab) { footer }
        }
        .task { await model.load(from: env) }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(model.validationErrors, id: \.self) { e in
                Label(e, systemImage: "exclamationmark.circle").foregroundStyle(.red).font(.callout)
            }
            if let error = model.errorMessage { ErrorBanner(message: error) { model.errorMessage = nil } }
            HStack {
                if let status = model.statusMessage { Text(status).font(.callout).foregroundStyle(.secondary) }
                Spacer()
                Button("Revert") { model.revert() }.disabled(!model.hasChanges)
                Button("Save") { Task { await model.save(to: env) } }
                    .keyboardShortcut("s")
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.hasChanges || !model.validationErrors.isEmpty)
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
        .background(.bar)
    }

    private var agentInstructions: Binding<String> {
        Binding(get: { model.draft.agentInstructions ?? AgentPrompt.defaultInstructions },
                set: { model.draft.agentInstructions = $0 == AgentPrompt.defaultInstructions ? nil : $0 })
    }

    private var agentForm: some View {
        Form {
            Section {
                TextEditor(text: agentInstructions)
                    .font(.body.monospaced())
                    .frame(minHeight: 220)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: 6))
                HStack {
                    Text(model.draft.agentInstructions == nil ? "Using the default instructions." : "Using your custom instructions.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Reset to default") { model.draft.agentInstructions = nil }
                        .disabled(model.draft.agentInstructions == nil)
                }
            } header: {
                Text("Agent instructions (system prompt)")
            } footer: {
                FormNote("Describe who the agent is and how it should answer: role, tone, focus, language, level of detail. Used everywhere: meetings, chat, documents, analysis, research and summaries. Click Save to apply; the next answer uses the new instructions.")
            }
            Section {
                Text(AgentPrompt.fixedRules).font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            } header: {
                Text("Always applied (cannot be changed)")
            } footer: {
                FormNote("These safety rules are added after your instructions so the agent never invents figures or takes actions on systems.")
            }
            Section {
                Text(MeetingAssistant.meetingRules).font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            } header: {
                Text("Added in meetings")
            } footer: {
                FormNote("In meetings the agent also uses its name from Voice & Listening (currently “\(env.agentName)”) and keeps spoken answers short.")
            }
        }
        .formStyle(.grouped)
    }

    /// Communication & Meeting Behaviour.
    private var behaviourForm: some View {
        Form {
            Section {
                Picker("Speaking style", selection: $model.draft.listening.communication.style) {
                    ForEach(CommunicationSettings.Style.allCases) { Text($0.title).tag($0) }
                }
                Picker("Answer length", selection: $model.draft.listening.communication.length) {
                    ForEach(CommunicationSettings.Length.allCases) { Text($0.title).tag($0) }
                }
            } header: {
                Text("Communication")
            } footer: {
                FormNote("\(env.agentName) speaks like a colleague: conclusions rather than how it got them, no timestamps or technical narration, and it says clearly what is confirmed and what still needs checking.")
            }
            Section {
                Toggle("Speak only when invited or addressed by name", isOn: $model.draft.listening.silentByDefault)
                Toggle("Detect when someone addresses \(env.agentName)", isOn: $model.draft.listening.directQuestionDetection)
                Toggle("Understand follow-up questions without the name", isOn: $model.draft.listening.followUpContext)
                if model.draft.listening.followUpContext {
                    Stepper("Follow-up window: \(model.draft.listening.followUpWindowSeconds) s", value: $model.draft.listening.followUpWindowSeconds, in: 5...60, step: 5)
                }
                LabeledContent("Unsolicited spoken interventions", value: "Off")
            } header: {
                Text("When to speak")
            } footer: {
                FormNote("Questions between participants are never answered. A question addressed to someone else by name, or a change of topic, ends the follow-up window. When it is unclear who a question is for, \(env.agentName) stays silent.")
            }
            Section {
                Toggle("Stop when someone says “stop” (or “\(env.agentName), stop”)", isOn: $model.draft.listening.communication.stopOnRequest)
                LabeledContent("Other voices while speaking", value: model.draft.listening.bargeIn ? "Interrupt" : "Finish the answer")
            } header: {
                Text("Turn-taking")
            } footer: {
                FormNote("\(env.agentName) waits until the speaker has finished; an unfinished sentence gets a little more time.")
            }
            Section {
                Toggle("Background analysis without speaking", isOn: $model.draft.listening.communication.backgroundAnalysis)
                Toggle("Understand the shared Teams screen", isOn: $model.draft.listening.communication.screenUnderstanding)
                LabeledContent("Monitor participants' camera or microphone indicators", value: "Not available")
            } header: {
                Text("Background intelligence")
            } footer: {
                FormNote("Shared content is used silently and described only when someone asks. “Can you hear me?” is answered from the audio actually received, never from Teams icons.")
            }
        }
        .formStyle(.grouped)
    }

    private var aiForm: some View {
        Form {
            Section("Ollama") {
                TextField("Endpoint", text: $model.draft.ollama.endpoint)
                LabeledContent("Inference timeout") {
                    Stepper("\(Int(model.draft.ollama.requestTimeoutSeconds)) s", value: $model.draft.ollama.requestTimeoutSeconds, in: 10...1_800, step: 10)
                }
                LabeledContent("Keep model loaded") {
                    Stepper("\(model.draft.ollama.keepAliveMinutes) min", value: $model.draft.ollama.keepAliveMinutes, in: 0...240, step: 5)
                }
            }
            Section {
                Picker("Context window", selection: $model.draft.ollama.contextTokens) {
                    ForEach([4_096, 8_192, 16_384, 32_768, 65_536], id: \.self) { Text("\($0 / 1024)k tokens").tag($0) }
                }
                LabeledContent("Temperature") {
                    Slider(value: $model.draft.ollama.temperature, in: 0...1, step: 0.05) {
                        Text(String(format: "%.2f", model.draft.ollama.temperature))
                    }
                }
                Toggle("Enable model thinking by default", isOn: $model.draft.ollama.enableThinking)
            } header: {
                Text("Generation")
            } footer: {
                FormNote("A larger context window uses more unified memory. 16k is a good balance on a 24 GB Mac.")
            }
        }
        .formStyle(.grouped)
    }

    private var privacyForm: some View {
        Form {
            Section {
                Toggle("Local-only mode", isOn: $model.draft.privacy.localOnlyMode)
                Toggle("Allow web research", isOn: $model.draft.privacy.webResearchEnabled)
                    .disabled(model.draft.privacy.localOnlyMode)
            } header: {
                Text("Network")
            } footer: {
                FormNote("Local-only mode blocks every cloud service (Google Cloud TTS, web research). MeetMind never switches to a cloud service on its own.")
            }
            Section("Retention") {
                Stepper("Meetings: \(model.draft.retention.meetingRetentionDays) days", value: $model.draft.retention.meetingRetentionDays, in: 1...3_650, step: 30)
                Stepper("Transcripts: \(model.draft.retention.transcriptRetentionDays) days", value: $model.draft.retention.transcriptRetentionDays, in: 1...3_650, step: 15)
                Stepper("Logs: \(model.draft.retention.logRetentionDays) days", value: $model.draft.retention.logRetentionDays, in: 1...365, step: 5)
                Stepper(model.draft.retention.screenshotRetentionDays == 0 ? "Shared-screen screenshots: not stored" : "Shared-screen screenshots: \(model.draft.retention.screenshotRetentionDays) days",
                        value: $model.draft.retention.screenshotRetentionDays, in: 0...90)
            }
            Section("Audit log") {
                if model.auditEntries.isEmpty { Text("No entries.").foregroundStyle(.secondary) }
                ForEach(model.auditEntries) { e in
                    HStack {
                        Text(e.action).font(.callout.monospaced())
                        Text(e.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Spacer()
                        Text(e.timestamp, format: .dateTime.day().month().hour().minute().second()).font(.caption).foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var storageForm: some View {
        Form {
            Section("Location") {
                LabeledContent("Data folder") {
                    Text(model.paths.root.path).textSelection(.enabled).font(.callout.monospaced())
                }
                Button("Show in Finder") { model.reveal(.database) }
            }
            Section("Database") {
                HStack {
                    Button("Back up now") { Task { await model.backup() } }
                    Button("Check integrity") { Task { await model.checkIntegrity() } }
                    Spacer()
                    Button("Open backups folder") { model.reveal(.backups) }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var logsView: some View {
        VStack(alignment: .leading) {
            HStack {
                Picker("Log level", selection: $model.draft.logging.level) {
                    ForEach(LogLevel.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .frame(width: 220)
                Spacer()
                Button("Reload") { model.reloadLogs() }
                Button("Show in Finder") { model.reveal(.logs) }
            }
            Text("Logs are redacted automatically. Credentials and meeting content are never written.")
                .font(.caption).foregroundStyle(.secondary)
            ScrollView {
                Text(model.logLines.joined(separator: "\n"))
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
        }
        .padding()
    }
}
