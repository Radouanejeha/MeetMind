import AppKit
import Foundation
import MeetMindCore
import Observation

/// App-wide state shared by all screens. Owns the core container and long-lived view models.
@MainActor
@Observable
final class AppEnvironment {
    enum LaunchState {
        case launching
        case ready(CoreContainer)
        case failed(String)
    }

    private(set) var launchState: LaunchState = .launching
    private(set) var settings = AppSettings()
    private(set) var ollama = OllamaClient()
    private(set) var models: [ModelDescriptor] = []
    private(set) var modelsError: String?
    private(set) var services: [ServiceSnapshot] = []
    private(set) var resources: ResourceSnapshot?
    private(set) var assistant: AssistantViewModel?
    private(set) var ttsKeyConfigured = false
    /// Set when the key exists but cannot be read (e.g. Keychain access denied after a re-sign).
    private(set) var ttsKeyError: String?
    let speech = SpeechEngine()
    private(set) var meetingSession: MeetingSession?
    private(set) var intelligence: MeetingIntelligence?
    let activator = MeetingActivator()
    /// Minutes document generated when a meeting ends.
    let minutes = MeetingMinutesController()
    /// Live view of the Teams meeting window (Screen tab and the large Teams Screen window).
    let teamsScreen = TeamsScreenStream()
    var panelTab: IntelligencePanelView.Tab = .ask
    var settingsTab: SettingsTab = .agent
    /// Opens the main window (captured from SwiftUI's openWindow).
    var openMainWindow: (() -> Void)?
    private var whisperServer: WhisperServer?
    private var vectors: VectorStore?
    private var crawler: WebsiteCrawler?
    /// Live progress of website crawls (Knowledge Bases → Websites).
    var crawlProgress: [UUID: CrawlProgress] = [:]
    /// Background maintenance message (e.g. rebuilding the vector index), shown in Knowledge Bases.
    private(set) var knowledgeMaintenance: String?
    private var analytics: AnalyticsEngine?
    /// Sidebar selection (lets screens navigate, e.g. "Investigate" from a meeting).
    var selection: SidebarItem? = .dashboard
    /// Problem statement handed from a meeting to the BI screen.
    var pendingProblem: String?
    /// Dataset handed from Data Sources to the BI screen.
    var pendingDataset: (spec: DatasetSpec, columns: [String])?
    /// Problems detected during the current meeting (Business Analyst mode).
    private(set) var detectedProblems: [DetectedProblem] = []
    private var detectingProblem = false
    /// Set by the Meetings page: start the next session as a guest participant in the call.
    var guestJoinRequested = false
    /// Content shown in the presentation window (screen-share fallback for Teams).
    var presentation: PresentationContent?
    /// Knowledge bases used by meeting answers and the chat (empty = all).
    var activeKnowledgeBaseIDs: Set<UUID> = []

    private var monitorTask: Task<Void, Never>?
    private let log = Log("app")

    var core: CoreContainer? {
        if case .ready(let core) = launchState { return core }
        return nil
    }

    var agentName: String { settings.listening.agentName.isEmpty ? "MeetMind" : settings.listening.agentName }
    /// Name the guest participant uses in Teams.
    var guestDisplayName: String { agentName == "MeetMind" ? "MeetMind AI (AI Assistant)" : "\(agentName) (AI Assistant)" }

    var reasoningModel: ModelDescriptor? {
        ModelCatalog.resolve(preferred: settings.models.reasoningModel, for: .reasoning, in: models)
    }

    func bootstrap() async {
        guard case .launching = launchState else { return }
        do {
            let (core, settings) = try await CoreContainer.bootstrap(paths: try AppPaths.standard())
            self.settings = settings
            AgentPrompt.setInstructions(settings.agentInstructions)
            ollama = core.makeOllamaClient(settings: settings)
            await core.registerServices(ollama: ollama)
            assistant = AssistantViewModel(core: core, environment: self)
            intelligence = MeetingIntelligence(servicesProvider: { [weak self] in await self?.intelligenceServices() })
            intelligence?.agentName = settings.listening.agentName
            intelligence?.communication = settings.listening.communication
            intelligence?.screenProvider = { [weak self] in
                guard let source = await self?.currentScreenSource(), let frame = try? await ScreenSources.capture(source) else { return nil }
                let ocr = await Task.detached { ScreenSources.ocr(frame.jpeg) }.value
                return (frame.jpeg, ocr)
            }
            meetingSession = makeMeetingSession(core)
            launchState = .ready(core)
            await core.applyRetention(settings)
            await importProvisionedTTSKey(core)
            refreshTTSKeyState()
            log.info("Google TTS key available: \(ttsKeyConfigured)")
            log.info("MeetMind AI launched")
            await core.services.startAll()
            services = await core.services.snapshot()
            await refreshModels()
            startMonitoring(core)
            registerShortcuts()
            startKnowledgeMaintenance(core)
        } catch {
            log.error("launch failed: \(error.localizedDescription)")
            launchState = .failed(error.localizedDescription)
        }
    }

    func refreshModels() async {
        do {
            let loaded = try await ModelCatalog.load(using: ollama)
            // A partial/slow response must not wipe a known-good catalog.
            if !loaded.isEmpty || models.isEmpty { models = loaded }
            modelsError = nil
        } catch {
            if case OllamaError.unreachable = error { models = [] }
            modelsError = error.localizedDescription
        }
    }

    func refreshServices() async {
        guard let core else { return }
        services = await core.services.refreshHealth()
    }

    func updateSettings(_ newValue: AppSettings) async throws {
        guard let core else { return }
        try await core.settingsRepository.save(newValue)
        let shortcutsChanged = newValue.shortcuts != settings.shortcuts
        let clientChanged = newValue.ollama.endpoint != settings.ollama.endpoint
            || newValue.ollama.requestTimeoutSeconds != settings.ollama.requestTimeoutSeconds
        settings = newValue
        LogSystem.setLevel(newValue.logging.level)
        if shortcutsChanged { registerShortcuts() }
        intelligence?.agentName = newValue.listening.agentName
        intelligence?.communication = newValue.listening.communication
        AgentPrompt.setInstructions(newValue.agentInstructions)
        try? await core.audit.record(action: "settings.updated")
        if clientChanged {
            ollama = core.makeOllamaClient(settings: newValue)
            await core.services.register(OllamaService(client: ollama))
            await refreshServices()
            await refreshModels()
        }
    }

    // MARK: Meetings

    private func makeMeetingSession(_ core: CoreContainer) -> MeetingSession {
        let hooks = MeetingHooks(
            answer: { [weak self] question, source, transcript in
                guard let self else { throw OllamaError.modelNotFound("reasoning model") }
                if let intelligence = await self.intelligence {
                    let spoken = await self.settings.listening.mayVoiceAnswers
                    return try await intelligence.ask(question, transcript: transcript, spoken: spoken, askedBy: source)
                }
                guard let assistant = await self.makeMeetingAssistant() else { throw OllamaError.modelNotFound("reasoning model") }
                let passages = await self.retrieveKnowledge(for: question, limit: 4)
                var knowledge = passages.isEmpty ? "" : KnowledgeService.evidenceBlock(passages)
                if let analysis = try? await self.analysisRepository?.latestEvidence() { knowledge += "\n\n" + analysis }
                let reply = try await assistant.answer(question: question, askedBy: source, transcript: transcript,
                                                       knowledge: knowledge.isEmpty ? nil : knowledge)
                return MeetingAnswer(text: reply.text, sources: Array(NSOrderedSet(array: passages.map(\.citation))) as? [String] ?? [])
            },
            speak: { [weak self] text in self?.speak(text, queue: true) },
            stopSpeaking: { [weak self] in self?.speech.stop() },
            isSpeaking: { [weak self] in self?.speech.isActive ?? false },
            onEntry: { [weak self] entry in self?.intelligence?.ingest(entry) })
        var routedHooks = hooks
        let plainAnswer = hooks.answer
        routedHooks.streamAnswer = { [weak self] question, source, transcript, onSentence in
            guard let intelligence = await self?.intelligence else { return try await plainAnswer(question, source, transcript) }
            return try await intelligence.ask(question, transcript: transcript, spoken: true, askedBy: source, onSentence: onSentence)
        }
        routedHooks.routePlayback = { [weak self] player in self?.speech.playbackOverride = player }
        routedHooks.recentlySpoken = { [weak self] in self?.speech.recentlySpoken.map(\.text) ?? [] }
        routedHooks.describeScreen = { [weak self] jpeg, ocr in
            guard let intelligence = await self?.intelligence, await self?.settings.listening.communication.screenUnderstanding != false else { return "" }
            return await intelligence.analyzeScreen(jpeg: jpeg, ocr: ocr, fingerprint: nil)
        }
        routedHooks.meetingStarted = { [weak self] meeting in self?.intelligence?.meetingStarted(meeting) }
        routedHooks.meetingEnded = { [weak self] meeting, entries in
            guard let self else { return }
            self.intelligence?.meetingEnded(meeting, entries: entries)
            self.minutes.generate(meeting: meeting, entries: entries, env: self)
        }
        return MeetingSession(repository: core.meetings, whisperProvider: { [weak self] in
            guard let self else { throw WhisperError.notRunning }
            return try await self.startWhisper()
        }, hooks: routedHooks)
    }

    /// Vision-capable model for shared-screen analysis (never a text-only model).
    func makeScreenAnalyzer() -> ScreenAnalyzer? {
        guard let model = ModelCatalog.resolve(preferred: settings.models.visionModel, for: .vision, in: models) else { return nil }
        return ScreenAnalyzer(client: ollama, model: model.name)
    }

    /// Loads the reasoning model into memory ahead of the first question (removes the
    /// multi-second cold start from the first spoken answer).
    func warmUpReasoningModel() {
        if let intelligence { intelligence.warmUp(); return }
        guard let model = reasoningModel else { return }
        let client = ollama
        Task.detached {
            let request = ChatRequest(model: model.name, messages: [ChatMessage(role: .user, content: "Hi")], think: false,
                                      options: GenerationOptions(numCtx: GenerationOptions.sharedContext, numPredict: 1), keepAlive: "30m")
            _ = try? await client.chat(request)
        }
    }

    func makeMeetingAssistant() -> MeetingAssistant? {
        guard let model = reasoningModel else { return nil }
        var assistant = MeetingAssistant(client: ollama, model: model.name,
                                thinking: model.capabilities.contains(.thinking) ? false : nil,
                                options: GenerationOptions(temperature: 0.3, numCtx: GenerationOptions.sharedContext, numPredict: 250))
        assistant.communication = settings.listening.communication
        return assistant
    }

    /// Starts the local whisper.cpp server on first use and keeps it running.
    func startWhisper() async throws -> WhisperServer {
        guard let core else { throw WhisperError.notRunning }
        if let server = whisperServer {
            try await server.start()
            return server
        }
        let server = WhisperServer(configuration: try WhisperServer.configuration(paths: core.paths))
        whisperServer = server
        try await server.start()
        await refreshServices()
        return server
    }

    // MARK: Analytics, connectors, research

    var analysisRepository: AnalysisRepository? { core.map { AnalysisRepository(database: $0.database) } }
    var connectorStore: ConnectorStore? { core.map { ConnectorStore(database: $0.database, keychain: $0.keychain, audit: $0.audit) } }
    var researchRepository: ResearchRepository? { core.map { ResearchRepository(database: $0.database) } }

    /// Starts the local Python analytics worker on first use.
    func analyticsEngine() async throws -> AnalyticsEngine {
        guard let core else { throw AnalyticsError.startFailed("app not ready") }
        if analytics == nil {
            guard let script = Bundle.main.url(forResource: "meetmind_worker", withExtension: "py") else {
                throw AnalyticsError.runtimeMissing("worker script missing from the app bundle")
            }
            analytics = try AnalyticsEngine.make(paths: core.paths, workerScript: script)
        }
        guard let analytics else { throw AnalyticsError.runtimeMissing("unavailable") }
        try await analytics.start()
        return analytics
    }

    func dataConnectorService() async throws -> DataConnectorService {
        guard let store = connectorStore else { throw AnalyticsError.startFailed("app not ready") }
        return DataConnectorService(engine: try await analyticsEngine(), store: store)
    }

    func thinkingFlag(for model: ModelDescriptor) -> Bool? { model.capabilities.contains(.thinking) ? false : nil }

    /// Configuration screens live in Settings; map old destinations to the right tab.
    func navigate(to item: SidebarItem) {
        switch item {
        case .meetings: settingsTab = .meetings; selection = .settings
        case .voice: settingsTab = .voice; selection = .settings
        case .aiModels: settingsTab = .models; selection = .settings
        default: selection = item
        }
    }

    private func considerProblemDetection(_ entry: TranscriptEntry) {
        guard let session = meetingSession, session.options.mode == .analyst, !detectingProblem,
              ProblemDetector.mightContainProblem(entry.text), let model = reasoningModel else { return }
        detectingProblem = true
        let entries = session.entries
        let known = detectedProblems
        let detector = ProblemDetector(client: ollama, model: model.name)
        Task {
            defer { detectingProblem = false }
            if let problem = try? await detector.detect(in: entries, known: known) {
                detectedProblems.append(problem)
                log.info("problem detected in meeting")
            }
        }
    }

    func clearDetectedProblems() { detectedProblems = [] }

    // MARK: Meeting intelligence

    // MARK: Websites and knowledge maintenance

    func websiteStore() -> WebsiteStore? { core.map { WebsiteStore(database: $0.database) } }

    func websiteCrawler() -> WebsiteCrawler? {
        if let crawler { return crawler }
        guard let store = websiteStore() else { return nil }
        let created = WebsiteCrawler(
            store: store,
            knowledgeProvider: { [weak self] in
                guard let self else { throw AnalyticsError.startFailed("app closing") }
                return try await self.knowledgeService()
            },
            renderer: { url, allow, internalNetwork in
                try await BrowserRenderer.shared.render(url, allow: allow, allowPrivateNetwork: internalNetwork)
            },
            onProgress: { [weak self] progress in
                await MainActor.run { self?.crawlProgress[progress.websiteID] = progress }
            })
        crawler = created
        return created
    }

    /// Names from the knowledge bases and websites, so speech recognition spells them correctly.
    func knowledgeVocabulary() async -> [String] {
        var names = ((try? await websiteStore()?.websites()) ?? []).map(\.name)
        names += ((try? await knowledgeService().knowledgeBases()) ?? []).map { $0.name.replacingOccurrences(of: "Website: ", with: "") }
        return Array(NSOrderedSet(array: names.filter { !$0.isEmpty })) as? [String] ?? []
    }

    /// Retrieval weight per knowledge base from website trust levels (websites are not more
    /// authoritative than internal documents unless configured).
    func knowledgeWeights() async -> [UUID: Double] {
        let sites = (try? await websiteStore()?.websites()) ?? []
        return Dictionary(sites.compactMap { s in s.knowledgeBaseID.map { ($0, s.configuration.trust.weight) } }, uniquingKeysWith: min)
    }

    /// At launch: resume-able crawls after a restart, vectors rebuilt into SQLite (one-time after
    /// the move from Qdrant, then self-healing), and scheduled website synchronisation.
    private func startKnowledgeMaintenance(_ core: CoreContainer) {
        Task { [weak self] in
            guard let self else { return }
            let store = WebsiteStore(database: core.database)
            if let recovered = try? await store.recoverInterruptedCrawls(), recovered > 0 {
                self.log.info("\(recovered) interrupted website crawl(s) can be resumed")
            }
            if self.models.contains(where: { $0.capabilities.contains(.embedding) }) {
                do {
                    let service = try await self.knowledgeService()
                    let rebuilt = try await service.rebuildMissingVectors { done, total in
                        await MainActor.run { self.knowledgeMaintenance = "Updating the search index: \(done) of \(total) passages" }
                    }
                    if let knowledge = await self.meetingKnowledgeStore() {
                        while await knowledge.retryPendingEmbeddings(limit: 100) > 0 {
                            await MainActor.run { self.knowledgeMaintenance = "Updating meeting knowledge in the search index…" }
                        }
                    }
                    if rebuilt > 0 { self.log.info("rebuilt \(rebuilt) vectors in SQLite") }
                } catch {
                    self.log.warning("vector rebuild: \(error.localizedDescription)")
                }
                self.knowledgeMaintenance = nil
            }
            // Scheduled synchronisation: on startup when configured, then hourly checks.
            while !Task.isCancelled {
                for site in (try? await store.websites()) ?? [] where site.configuration.syncFrequency != .manual || site.configuration.syncOnStartup {
                    if WebsiteCrawler.isSyncDue(site) || (site.configuration.syncOnStartup && site.lastCrawlAt.map { Date().timeIntervalSince($0) > 3_600 } ?? true) {
                        await self.websiteCrawler()?.start(site.id, mode: site.lastCrawlAt == nil ? .full : .sync)
                    }
                }
                try? await Task.sleep(for: .seconds(3_600))
            }
        }
    }

    /// The Teams window to read when someone asks about the shared screen (only during a meeting).
    func currentScreenSource() -> ScreenSource? {
        guard settings.listening.communication.screenUnderstanding, meetingSession?.isListening == true else { return nil }
        return meetingSession?.options.screenSource ?? .teams
    }

    /// The vector index (a table in the single SQLite database, shared by documents, websites and meeting knowledge).
    func vectorStore() async -> VectorStore? {
        guard let core else { return nil }
        if vectors == nil { vectors = VectorStore(database: core.database) }
        return vectors
    }

    func meetingKnowledgeStore() async -> MeetingKnowledgeStore? {
        guard let core else { return nil }
        let embedding = ModelCatalog.resolve(preferred: settings.models.embeddingModel, for: .embedding, in: models)?.name
        return MeetingKnowledgeStore(database: core.database, vectors: await vectorStore(), ollama: ollama, embeddingModel: embedding)
    }

    func intelligenceServices() async -> IntelligenceServices? {
        guard let core, let model = reasoningModel, let knowledge = await meetingKnowledgeStore() else { return nil }
        let vision = ModelCatalog.resolve(preferred: settings.models.visionModel, for: .vision, in: models)?.name
        return IntelligenceServices(
            ollama: ollama, reasoningModel: model.name, visionModel: vision, knowledge: knowledge, meetings: core.meetings,
            documents: { [weak self] q in await self?.retrieveKnowledge(for: q, limit: 4) ?? [] },
            latestAnalysis: { [weak self] in try? await self?.analysisRepository?.latestEvidence() },
            rerunAnalysis: { [weak self] problem in await self?.rerunMatchingAnalysis(problem) },
            screenshotsDirectory: core.paths.url(.meetings).appendingPathComponent("screens", isDirectory: true),
            screenshotRetentionDays: settings.retention.screenshotRetentionDays)
    }

    /// Re-runs the saved investigation most similar to `problem` on its data file (if it still exists).
    func rerunMatchingAnalysis(_ problem: String) async -> InvestigationResult? {
        guard let core, let repo = analysisRepository, let saved = try? await repo.list() else { return nil }
        let words = Set(problem.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init).filter { $0.count > 3 })
        for analysis in saved.prefix(20) {
            guard let (result, _) = try? await repo.load(analysis.id) else { continue }
            let text = (result.request.title + " " + result.request.problemStatement).lowercased()
            let overlap = words.filter { text.contains($0) }.count
            guard overlap >= 2, let path = result.request.dataset.path, FileManager.default.fileExists(atPath: path),
                  let engine = try? await analyticsEngine() else { continue }
            let fresh = try? await InvestigationRunner(engine: engine, chartsDirectory: core.paths.url(.charts)).run(result.request)
            if let fresh { _ = try? await repo.save(fresh, narrative: nil, meetingID: meetingSession?.meeting?.id) }
            return fresh
        }
        return nil
    }

    /// Unified Ask MeetMind (panel / ⌥⌘Space). Speaks only when explicitly requested.
    func askMeetMind(_ question: String, speak: Bool) async throws -> MeetingAnswer {
        guard let intelligence else { throw OllamaError.modelNotFound("reasoning model") }
        let transcript = meetingSession?.entries ?? []
        let voice = speak && settings.listening.voiceResponses
        var speakSentence: (@MainActor (String) -> Void)?
        if voice { speakSentence = { [weak self] sentence in _ = self?.speak(sentence, queue: true) } }
        let answer = try await intelligence.ask(question, transcript: transcript, spoken: speak, onSentence: speakSentence)
        if voice, !answer.spokenDuringGeneration { self.speak(answer.text, queue: true) }
        return answer
    }

    /// Records one spoken question from the microphone and transcribes it locally.
    func recordVoiceQuestion() async -> String? {
        guard await AudioPermission.requestMicrophone(), let whisper = try? await startWhisper() else { return nil }
        let mic = MicrophoneCapture()
        guard let stream = try? mic.start(echoCancellation: true, deviceUID: settings.listening.inputDeviceUID) else { return nil }
        defer { mic.stop() }
        var config = AudioSegmenter.Configuration()
        config.endSilenceMs = Double(settings.listening.endOfTurnSilenceMs)
        var segmenter = AudioSegmenter(source: .microphone, configuration: config)
        let started = Date()
        for await chunk in stream {
            for case .segment(let segment) in segmenter.process(chunk) {
                return (try? await whisper.transcribe(samples: segment.samples))?.text
            }
            if Date().timeIntervalSince(started) > 15 { break }
        }
        return nil
    }

    /// Brings the main window to the front on Live AI Agent → Meeting (optionally a sidebar tab).
    func showPanel(tab: IntelligencePanelView.Tab? = nil) {
        if let tab { panelTab = tab }
        UserDefaults.standard.set("Meeting", forKey: "liveAgentTab")
        selection = .liveAgent
        if let window = NSApp.windows.first(where: { $0.isVisible && $0.styleMask.contains(.titled) && !($0 is NSPanel) && $0.frame.width > 600 }) {
            window.makeKeyAndOrderFront(nil)
        } else {
            openMainWindow?()
        }
        NSApp.activate()
    }

    func setSilent(_ on: Bool) {
        meetingSession?.setSilentMode(on)
        var s = settings
        s.listening.textOnlyResponses = on
        Task { try? await updateSettings(s) }
    }

    func registerShortcuts() {
        HotKeyCenter.shared.registerAll(settings.shortcuts,
            activate: { [weak self] in guard let self else { return }; Task { await self.activator.activate(self) } },
            ask: { [weak self] in self?.showPanel(tab: .ask) },
            toggleSilent: { [weak self] in guard let self else { return }; self.setSilent(!(self.meetingSession?.options.listening.textOnlyResponses ?? self.settings.listening.textOnlyResponses)) },
            stop: { [weak self] in self?.speech.stop() })
        if !HotKeyCenter.shared.failures.isEmpty { log.warning("shortcuts not registered: \(HotKeyCenter.shared.failures)") }
    }

    // MARK: Knowledge

    func knowledgeService() async throws -> KnowledgeService {
        guard let core, let vectors = await vectorStore() else { throw AnalyticsError.startFailed("app not ready") }
        return KnowledgeService(database: core.database, vectors: vectors, ollama: ollama)
    }

    /// Retrieves passages from the active knowledge bases; returns [] if none exist or retrieval fails.
    func retrieveKnowledge(for question: String, limit: Int = 6) async -> [RetrievedPassage] {
        do {
            let service = try await knowledgeService()
            var kbs = try await service.knowledgeBases().filter { $0.chunkCount > 0 }
            if !activeKnowledgeBaseIDs.isEmpty { kbs = kbs.filter { activeKnowledgeBaseIDs.contains($0.id) } }
            guard !kbs.isEmpty else { return [] }
            return try await service.search(question, in: kbs, limit: limit, weights: await knowledgeWeights())
        } catch {
            log.warning("knowledge retrieval skipped: \(error.localizedDescription)")
            return []
        }
    }

    // MARK: Speech

    /// Development provisioning: `open --env MEETMIND_IMPORT_TTS_KEY=… "MeetMind AI.app"` stores the key
    /// in the Keychain *from the app itself* (so the app owns the item and is never prompted).
    /// Debug builds only; the value is never logged or persisted anywhere else.
    private func importProvisionedTTSKey(_ core: CoreContainer) async {
        #if DEBUG
        guard let key = ProcessInfo.processInfo.environment["MEETMIND_IMPORT_TTS_KEY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { return }
        do {
            try core.keychain.set(key, for: SecretKey.googleCloudTTSAPIKey)
            try? await core.audit.record(action: "tts.credential.imported", detail: Redactor.mask(key))
            log.info("Google TTS key imported into the Keychain")
        } catch {
            log.error("Google TTS key import failed: \(error.localizedDescription)")
        }
        #endif
    }

    func refreshTTSKeyState() {
        guard let core else { return }
        do {
            ttsKeyConfigured = try core.keychain.get(SecretKey.googleCloudTTSAPIKey).map { !$0.isEmpty } ?? false
            ttsKeyError = nil
        } catch {
            ttsKeyConfigured = false
            ttsKeyError = "The saved Google API key could not be read from the Keychain (\(error.localizedDescription)). Paste the key again in Voice & Speech."
            log.warning("TTS key unreadable: \(error.localizedDescription)")
        }
    }

    /// Google Cloud TTS client using the key from the Keychain (read on demand, never cached in settings).
    func cloudTTSService() -> GoogleCloudTTSService? {
        guard let key = try? core?.keychain.get(SecretKey.googleCloudTTSAPIKey), !key.isEmpty else { return nil }
        return GoogleCloudTTSService(apiKey: key)
    }

    func speechDecision(for settings: AppSettings? = nil) -> SpeechPolicy.Decision {
        let decision = SpeechPolicy.decide(settings: settings ?? self.settings, hasCloudKey: ttsKeyConfigured)
        if let keyError = ttsKeyError, decision.mode != .googleCloud, (settings ?? self.settings).voice.mode == .googleCloud {
            return SpeechPolicy.Decision(mode: decision.mode, reason: keyError)
        }
        return decision
    }

    /// One-line description of the voice that will actually be used.
    var activeVoiceDescription: String {
        let d = speechDecision()
        switch d.mode {
        case .googleCloud: return "Google Cloud TTS · \(settings.voice.voiceName ?? GoogleCloudTTSService.defaultVoiceName)"
        case .localSystem: return "macOS voice (local fallback)"
        case .textOnly: return "Speech off (text only)"
        }
    }

    /// Speaks `text` with the engine allowed by the current settings (or `settings` for previews).
    func speak(_ text: String, using settings: AppSettings? = nil, queue: Bool = false) {
        let s = settings ?? self.settings
        if s.voice.mode == .googleCloud, !ttsKeyConfigured { refreshTTSKeyState() } // retry, e.g. after Keychain "Allow"
        let decision = speechDecision(for: s)
        log.info("speak chars=\(text.count) engine=\(decision.mode.rawValue) voice=\(s.voice.voiceName ?? "-")\(decision.reason.map { " reason=\($0)" } ?? "")")
        let request = SpeechRequest(text: text, mode: decision.mode,
                                    cloud: decision.mode == .googleCloud ? cloudTTSService() : nil,
                                    voice: VoiceSelection(settings: s.voice), volume: Float(s.voice.volume),
                                    fallbackToLocal: s.voice.fallbackToLocal)
        if queue { speech.enqueue(request) } else { speech.speak(request) }
    }

    func shutdown() async {
        await meetingSession?.stop()
        await whisperServer?.stop()
        await analytics?.stop()
        speech.stop()
        monitorTask?.cancel()
        assistant?.stop()
        await core?.services.stopAll()
        LogSystem.writer?.flush()
    }

    private func startMonitoring(_ core: CoreContainer) {
        monitorTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                let snapshot = await core.resourceMonitor.sample()
                guard let self else { return }
                self.resources = snapshot
                if tick % 10 == 9 { await self.refreshServices() }
                // After a reboot Ollama may start after MeetMind: keep retrying until models load.
                if self.models.isEmpty, tick % 3 == 2 { await self.refreshModels() }
                tick += 1
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}
