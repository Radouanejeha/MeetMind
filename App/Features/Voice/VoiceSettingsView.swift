import MeetMindCore
import Observation
import SwiftUI

@MainActor
@Observable
final class VoiceSettingsViewModel {
    enum ConnectionStatus: Equatable {
        case unknown, testing, connected(Int), failed(String)
    }

    private let core: CoreContainer
    var draft = AppSettings.Voice()
    private(set) var saved = AppSettings.Voice()
    var listening = ListeningSettings()
    private(set) var savedListening = ListeningSettings()
    private(set) var devices: [AudioInputDevice] = []
    let micTest = MicTestModel()
    var keyInput = ""
    private(set) var maskedKey: String?
    private(set) var connection: ConnectionStatus = .unknown
    private(set) var voices: [TTSVoice] = []
    private(set) var loadingVoices = false
    private(set) var statusMessage: String?
    var errorMessage: String?

    static let sampleText = "Good morning, everyone. This month, the mobile banking transaction failure rate rose from one point two to three point four percent. I recommend we review the October release before Friday."

    init(core: CoreContainer) { self.core = core }

    var hasChanges: Bool { draft != saved || listening != savedListening }
    var selectedVoice: TTSVoice? { voices.first { $0.name == draft.voiceName } }
    var pitchSupported: Bool { selectedVoice?.supportsPitch ?? !(draft.voiceName ?? "").contains("Chirp") }

    func load(_ env: AppEnvironment) async {
        saved = env.settings.voice
        draft = saved
        savedListening = env.settings.listening
        listening = savedListening
        devices = AudioDevices.inputDevices()
        refreshMaskedKey()
        if maskedKey != nil { await testConnection(env) }
    }

    private func refreshMaskedKey() {
        maskedKey = (try? core.keychain.get(SecretKey.googleCloudTTSAPIKey)).flatMap { $0 }.map(Redactor.mask)
    }

    /// Validates the key against Google first and stores it in the Keychain only if it works.
    func saveKey(_ env: AppEnvironment) async {
        let key = keyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        connection = .testing
        do {
            let count = try await GoogleCloudTTSService(apiKey: key).testConnection()
            try core.keychain.set(key, for: SecretKey.googleCloudTTSAPIKey)
            try? await core.audit.record(action: "tts.credential.saved", detail: Redactor.mask(key))
            keyInput = ""
            connection = .connected(count)
            statusMessage = "API key verified and stored in the Keychain."
            refreshMaskedKey()
            env.refreshTTSKeyState()
            await loadVoices(env)
        } catch {
            connection = .failed(error.localizedDescription)
        }
    }

    func removeKey(_ env: AppEnvironment) async {
        do {
            try core.keychain.remove(SecretKey.googleCloudTTSAPIKey)
            try? await core.audit.record(action: "tts.credential.removed")
            env.speech.stop()
            maskedKey = nil
            voices = []
            connection = .unknown
            statusMessage = "API key removed from the Keychain."
            env.refreshTTSKeyState()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func testConnection(_ env: AppEnvironment) async {
        guard let service = env.cloudTTSService() else { connection = .failed(TTSError.missingCredentials.localizedDescription); return }
        connection = .testing
        do {
            connection = .connected(try await service.testConnection())
            await loadVoices(env)
        } catch {
            connection = .failed(error.localizedDescription)
        }
    }

    func loadVoices(_ env: AppEnvironment) async {
        guard let service = env.cloudTTSService() else { return }
        loadingVoices = true
        defer { loadingVoices = false }
        do {
            voices = try await service.listVoices(languageCode: draft.languageCode)
            if let name = draft.voiceName, !voices.contains(where: { $0.name == name }) {
                draft.voiceName = voices.first?.name
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func changeLanguage(_ code: String, env: AppEnvironment) async {
        draft.languageCode = code
        if !(draft.voiceName ?? "").hasPrefix(code) {
            draft.voiceName = code == "en-US" ? GoogleCloudTTSService.defaultVoiceName : "en-GB-Studio-B"
        }
        await loadVoices(env)
    }

    func preview(_ env: AppEnvironment) {
        var settings = env.settings
        settings.voice = draft
        env.speak(Self.sampleText, using: settings)
    }

    func save(_ env: AppEnvironment) async {
        var settings = env.settings
        settings.voice = draft
        settings.listening = listening
        guard settings.validationErrors().isEmpty else { errorMessage = settings.validationErrors().joined(separator: " "); return }
        do {
            try await env.updateSettings(settings)
            saved = draft
            savedListening = listening
            statusMessage = "Voice and listening settings saved."
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func revert() { draft = saved; listening = savedListening }

    func refreshDevices() { devices = AudioDevices.inputDevices() }
}

struct VoiceSettingsView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var model: VoiceSettingsViewModel

    init(core: CoreContainer) { _model = State(initialValue: VoiceSettingsViewModel(core: core)) }

    var body: some View {
        Form {
            if let error = model.errorMessage { ErrorBanner(message: error) { model.errorMessage = nil } }
            outputSection
            credentialSection
            voiceSection
            testSection
            listeningSection
            turnTakingSection
            privacySection
        }
        .formStyle(.grouped)
        .navigationTitle("Voice & Speech")
        .safeAreaInset(edge: .bottom) { footer }
        .task { await model.load(env) }
    }

    private var footer: some View {
        HStack {
            if let status = model.statusMessage { Text(status).font(.callout).foregroundStyle(.secondary) }
            Spacer()
            Button("Revert") { model.revert() }.disabled(!model.hasChanges)
            Button("Save") { Task { await model.save(env) } }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("s")
                .disabled(!model.hasChanges)
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
        .background(.bar)
    }

    private var outputSection: some View {
        Section {
            Picker("Speech output", selection: $model.draft.mode) {
                ForEach(SpeechOutputMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            Toggle("Use the macOS voice if Google Cloud TTS is unavailable", isOn: $model.draft.fallbackToLocal)
                .disabled(model.draft.mode != .googleCloud)
            var preview = env.settings
            let _ = preview.voice = model.draft
            let decision = env.speechDecision(for: preview)
            if let reason = decision.reason {
                Label(reason, systemImage: "info.circle").foregroundStyle(.orange).font(.callout)
            }
        } header: {
            Text("Output")
        } footer: {
                FormNote("Google Cloud TTS is the primary engine. The macOS voice works offline. Text only turns speech off.")
        }
    }

    private var credentialSection: some View {
        Section {
            if let masked = model.maskedKey {
                LabeledContent("API key") {
                    HStack {
                        Text(masked).font(.body.monospaced())
                        Image(systemName: "lock.fill").foregroundStyle(.secondary).help("Stored in the macOS Keychain")
                    }
                }
            }
            HStack {
                SecureField("API key", text: $model.keyInput,
                            prompt: Text(model.maskedKey == nil ? "Paste your Google Cloud API key" : "Paste a new key to replace it"))
                    .labelsHidden()
                    .onSubmit { Task { await model.saveKey(env) } }
                Button("Verify & Save") { Task { await model.saveKey(env) } }
                    .disabled(model.keyInput.trimmingCharacters(in: .whitespaces).isEmpty || model.connection == .testing)
            }
            HStack {
                connectionLabel
                Spacer()
                Button("Test connection") { Task { await model.testConnection(env) } }
                    .disabled(model.maskedKey == nil || model.connection == .testing)
                if model.maskedKey != nil {
                    Button("Remove key", role: .destructive) { Task { await model.removeKey(env) } }
                }
            }
        } header: {
            Text("Google Cloud credentials")
        } footer: {
                FormNote("The key is checked against Google before it is saved. It is stored only in the macOS Keychain and is never written to logs or settings. In Google Cloud Console, restrict it to the Cloud Text-to-Speech API and set a quota.")
        }
    }

    @ViewBuilder
    private var connectionLabel: some View {
        switch model.connection {
        case .unknown: Label("Not tested", systemImage: "circle.dashed").foregroundStyle(.secondary)
        case .testing: HStack { ProgressView().controlSize(.small); Text("Testing…") }
        case .connected(let n): Label("Connected – \(n) English (US) voices available", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed(let m): Label(m, systemImage: "xmark.octagon.fill").foregroundStyle(.red).lineLimit(3)
        }
    }

    private var voiceSection: some View {
        Section {
            Picker("Language", selection: Binding(get: { model.draft.languageCode },
                                                  set: { code in Task { await model.changeLanguage(code, env: env) } })) {
                ForEach(GoogleCloudTTSService.supportedLanguages, id: \.code) { Text($0.name).tag($0.code) }
            }
            Picker("Voice", selection: $model.draft.voiceName) {
                if model.voices.isEmpty, let name = model.draft.voiceName {
                    Text(name).tag(Optional(name))
                }
                ForEach(Dictionary(grouping: model.voices, by: \.family).sorted { $0.value[0].qualityRank < $1.value[0].qualityRank }, id: \.key) { family, voices in
                    Section(family) {
                        ForEach(voices) { v in
                            Text(v.displayName + (v.name == GoogleCloudTTSService.defaultVoiceName ? "  (default)" : ""))
                                .tag(Optional(v.name))
                        }
                    }
                }
            }
            .disabled(model.loadingVoices)
            LabeledContent("Speaking speed") {
                HStack {
                    Slider(value: $model.draft.speakingRate, in: 0.5...1.5, step: 0.05)
                    Text(String(format: "%.2f×", model.draft.speakingRate)).monospacedDigit().frame(width: 52)
                }
            }
            LabeledContent("Pitch") {
                HStack {
                    Slider(value: $model.draft.pitch, in: -10...10, step: 0.5)
                    Text(String(format: "%+.1f", model.draft.pitch)).monospacedDigit().frame(width: 52)
                }
            }
            .disabled(!model.pitchSupported)
            .help(model.pitchSupported ? "Semitones" : "Chirp voices do not support pitch.")
            LabeledContent("Volume") {
                Slider(value: $model.draft.volume, in: 0...1)
            }
            Picker("Audio format", selection: $model.draft.encoding) {
                ForEach(TTSAudioEncoding.allCases) { Text($0.title).tag($0) }
            }
        } header: {
            HStack {
                Text("Voice")
                if model.loadingVoices { ProgressView().controlSize(.mini) }
            }
        } footer: {
                FormNote("English only. Voices are loaded live from Google. Gemini-based voices are excluded.")
        }
    }

    private var testSection: some View {
        Section("Test") {
            Text(VoiceSettingsViewModel.sampleText).font(.callout).foregroundStyle(.secondary)
            HStack {
                if env.speech.isActive {
                    Button { env.speech.stop() } label: { Label("Stop", systemImage: "stop.fill") }
                } else {
                    Button { model.preview(env) } label: { Label("Test voice", systemImage: "play.fill") }
                        .buttonStyle(.borderedProminent)
                }
                Spacer()
                switch env.speech.state {
                case .idle: EmptyView()
                case .preparing: HStack { ProgressView().controlSize(.small); Text("Synthesizing…") }
                case .speaking(let kind): Label("Speaking with \(kind.rawValue)", systemImage: "waveform").foregroundStyle(.tint)
                }
            }
            if let ms = env.speech.timeToFirstAudioMs {
                KeyValueRow(key: "Time to first audio", value: "\(Int(ms)) ms")
            }
            if let notice = env.speech.notice { Label(notice, systemImage: "arrow.triangle.branch").foregroundStyle(.orange) }
            if let error = env.speech.lastError { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
        }
    }

    private var listeningSection: some View {
        Section {
            Picker("Microphone", selection: $model.listening.inputDeviceUID) {
                Text("System default").tag(String?.none)
                ForEach(model.devices) { d in
                    Label(d.name + (d.isDefault ? " (default)" : ""), systemImage: d.symbol).tag(Optional(d.id))
                }
            }
            HStack {
                Button(model.micTest.isRunning ? "Stop test" : "Test microphone") {
                    if model.micTest.isRunning { model.micTest.stop() } else { model.micTest.start(model.listening) }
                }
                if model.micTest.isRunning || model.micTest.level > 0 {
                    ProgressView(value: Double(min(1, model.micTest.level * 8))).tint(model.micTest.speaking ? .green : .secondary)
                    Text(model.micTest.speaking ? "Speech" : "Silence").font(.caption.monospaced())
                        .foregroundStyle(model.micTest.speaking ? .green : .secondary).frame(width: 52)
                }
                Spacer()
                Button { model.refreshDevices() } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.borderless)
                    .help("Refresh device list (e.g. after connecting a headset)")
            }
            if let error = model.micTest.error { Text(error).font(.caption).foregroundStyle(.red) }
            LabeledContent("Noise suppression") {
                HStack {
                    Text(model.micTest.micMode).foregroundStyle(.secondary)
                    Button("Voice Isolation…") { AudioDevices.showMicrophoneModePicker() }
                        .help("Apple's neural noise suppression. macOS shows this option while the microphone is in use (start a mic test first).")
                }
            }
            Toggle("Echo cancellation (don't hear my own voice from the speakers)", isOn: $model.listening.echoCancellation)
            LabeledContent("Voice detection sensitivity") {
                HStack {
                    Slider(value: $model.listening.vadSensitivity, in: 0.5...2, step: 0.25)
                    Text(model.listening.vadSensitivity < 0.9 ? "Low" : model.listening.vadSensitivity > 1.3 ? "High" : "Normal")
                        .font(.caption).frame(width: 52)
                }
            }
        } header: {
            Text("Listening")
        } footer: {
            FormNote("Background noise is handled in three layers: Apple voice processing on the microphone, Voice Isolation (turn it on from the menu bar while the mic is active), and an adaptive noise floor that ignores steady sounds like fans and air conditioning. Keyboard clicks are rejected because they are too short and sparse to be speech. Lower sensitivity ignores distant voices.")
        }
    }

    private var turnTakingSection: some View {
        Section {
            LabeledContent("Respond after silence of") {
                HStack {
                    Slider(value: Binding(get: { Double(model.listening.endOfTurnSilenceMs) },
                                          set: { model.listening.endOfTurnSilenceMs = Int($0) }), in: 400...2_000, step: 100)
                    Text("\(model.listening.endOfTurnSilenceMs) ms").font(.caption.monospacedDigit()).frame(width: 64)
                }
            }
            Toggle("Smart turn detection (wait if I stop mid-sentence)", isOn: $model.listening.smartTurnDetection)
            Toggle("Let people interrupt MeetMind while it speaks", isOn: $model.listening.bargeIn)
            if model.listening.bargeIn {
                Stepper("Interrupt after \(model.listening.bargeInMinimumMs) ms of speech", value: $model.listening.bargeInMinimumMs, in: 150...1_000, step: 50)
            }
            TextField("Agent name", text: $model.listening.agentName, prompt: Text("MeetMind"))
                .help("Participants call the agent by this name: “\(model.listening.agentName), what do you think?”")
            TextField("Other spellings", text: Binding(
                get: { model.listening.alternateNames.joined(separator: ", ") },
                set: { model.listening.alternateNames = $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }),
                prompt: Text("Optional, e.g. Norah, Noura"))
                .help("Add spellings speech recognition might use for the name.")
            Toggle("Silent by default (silent observer)", isOn: $model.listening.silentByDefault)
            Toggle("Wake word “MeetMind”", isOn: $model.listening.requireWakeWord)
            Toggle("Detect questions addressed to MeetMind", isOn: $model.listening.directQuestionDetection)
            Toggle("Answer aloud when addressed directly", isOn: $model.listening.speakWhenAddressed)
            Toggle("Text-only responses (never speak)", isOn: $model.listening.textOnlyResponses)
            Toggle("Voice responses", isOn: $model.listening.voiceResponses)
            Toggle("Follow-up questions without repeating the wake word", isOn: $model.listening.followUpContext)
            Toggle("Finish the answer when interrupted", isOn: $model.listening.completeWhenInterrupted)
            if !model.listening.silentByDefault {
                Toggle("Answer my own questions without the wake word", isOn: $model.listening.speakAnswersToMyQuestions)
                Toggle("Answer other questions on screen", isOn: $model.listening.textAnswersForUnaddressedQuestions)
            }
            Stepper(model.listening.followUpWindowSeconds == 0 ? "Follow-up questions: off" : "Follow-up questions without the wake word for \(model.listening.followUpWindowSeconds) s",
                    value: $model.listening.followUpWindowSeconds, in: 0...60, step: 5)
        } header: {
            Text("Conversation")
        } footer: {
            FormNote("Call the agent by its name: “\(model.listening.agentName), what do you think?” or “…, \(model.listening.agentName)?”. It stays silent otherwise (silent observer), and you can always ask with ⌥⌘Space. Background analysis never speaks. It finishes its answer unless you stop it (⌥⌘X).")
        }
    }

    private var privacySection: some View {
        Section("Privacy") {
            Label("Only the sentences being spoken are sent to Google Cloud. Transcripts, documents and data stay on this Mac.",
                  systemImage: "lock.shield")
            Label("Local-only mode (Settings → Privacy) blocks Google Cloud TTS completely.", systemImage: "hand.raised")
        }
        .font(.callout)
    }
}


/// Live microphone check: level, voice detection and the active mic mode.
@MainActor
@Observable
final class MicTestModel {
    private(set) var isRunning = false
    private(set) var level: Float = 0
    private(set) var speaking = false
    private(set) var micMode = AudioDevices.activeMicrophoneMode.rawValue
    private(set) var error: String?
    private var capture: MicrophoneCapture?
    private var task: Task<Void, Never>?

    func start(_ settings: ListeningSettings) {
        error = nil
        Task {
            guard await AudioPermission.requestMicrophone() else { error = CaptureError.microphoneDenied.localizedDescription; return }
            do {
                let mic = MicrophoneCapture()
                let stream = try mic.start(echoCancellation: settings.echoCancellation, deviceUID: settings.inputDeviceUID)
                capture = mic
                isRunning = true
                var config = AudioSegmenter.Configuration()
                config.sensitivity = Float(settings.vadSensitivity)
                config.endSilenceMs = Double(settings.endOfTurnSilenceMs)
                task = Task { [weak self] in
                    var segmenter = AudioSegmenter(source: .microphone, configuration: config)
                    let started = Date()
                    for await chunk in stream {
                        _ = segmenter.process(chunk)
                        guard let self else { return }
                        self.level = segmenter.lastRMS
                        self.speaking = segmenter.isSpeaking
                        self.micMode = AudioDevices.activeMicrophoneMode.rawValue
                        if Date().timeIntervalSince(started) > 20 { self.stop(); return }
                    }
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func stop() {
        capture?.stop()
        capture = nil
        task?.cancel()
        isRunning = false
        speaking = false
    }
}
