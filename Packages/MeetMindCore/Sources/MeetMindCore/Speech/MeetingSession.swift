import Foundation
import Observation

public struct MeetingOptions: Sendable, Equatable {
    public var title: String
    public var captureMeetingAudio = true
    /// `nil` = all computer audio except MeetMind; otherwise one app (e.g. the browser running Teams).
    public var meetingAppBundleID: String?
    public var captureMicrophone = true
    public var mode: ParticipationMode = .interactive
    public var interruptWhenSomeoneSpeaks = false
    /// Microphone, VAD, turn-taking, barge-in and wake-word behaviour.
    public var listening = ListeningSettings()
    /// Guest-participant mode: MeetMind's voice goes to this output device (a virtual cable used as
    /// the microphone of MeetMind's guest window in the call) instead of the speakers.
    public var voiceOutputDeviceUID: String?

    public var isGuestParticipant: Bool { voiceOutputDeviceUID != nil }
    /// Guest mode: also play MeetMind's voice on this Mac's speakers.
    public var alsoPlayOnThisMac = false
    /// Watch the Teams window for shared-screen content (slides, dashboards, documents). Only Teams is read.
    public var screenSource: ScreenSource?
    /// Names the speech recogniser should spell correctly (knowledge bases, websites, organisations).
    public var vocabulary: [String] = []
    /// Capture the meeting from this input device (e.g. BlackHole 16ch set as the guest window's
    /// speaker) instead of screen-capturing an app. Contains everyone except MeetMind itself.
    public var meetingAudioDeviceUID: String?
    /// The operator confirms participants were told an AI assistant is listening.
    public var consentConfirmed = false

    public init(title: String) { self.title = title }
}

public struct MeetingAnswer: Sendable {
    public var text: String
    /// Documents consulted for the answer (shown on screen, never spoken).
    public var sources: [String]
    /// The answer was already spoken sentence by sentence while it was generated.
    public var spokenDuringGeneration = false

    public init(text: String, sources: [String] = []) {
        self.text = text
        self.sources = sources
    }
}

/// Integration points supplied by the app (LLM answering, voice output).
public struct MeetingHooks: Sendable {
    public var answer: @Sendable (_ question: String, _ askedBy: TranscriptSource, _ transcript: [TranscriptEntry]) async throws -> MeetingAnswer
    public var speak: @MainActor @Sendable (String) -> Void
    public var stopSpeaking: @MainActor @Sendable () -> Void
    public var isSpeaking: @MainActor @Sendable () -> Bool
    /// Called for every finalised transcript entry (e.g. for problem detection).
    public var onEntry: @MainActor @Sendable (TranscriptEntry) -> Void
    /// Routes agent speech through the capture engine (echo cancellation reference); nil restores.
    public var routePlayback: @MainActor @Sendable ((any AudioClipPlaying)?) -> Void = { _ in }
    /// Text the agent spoke recently (acoustic echo filter).
    public var recentlySpoken: @MainActor @Sendable () -> [String] = { [] }
    /// Meeting lifecycle (knowledge pipeline): called after start and after the meeting ends.
    public var meetingStarted: @MainActor @Sendable (MeetingRecord) -> Void = { _ in }
    public var meetingEnded: @MainActor @Sendable (MeetingRecord, [TranscriptEntry]) -> Void = { _, _ in }
    /// Describes a shared-screen frame (JPEG + OCR text) with a vision model.
    public var describeScreen: @Sendable (_ jpeg: Data, _ ocr: String) async throws -> String = { _, _ in "" }
    /// Spoken answers generated as a stream: each finished sentence is passed to `onSentence`
    /// (and spoken) while the rest is still being generated. nil = use `answer`.
    public var streamAnswer: (@Sendable (_ question: String, _ askedBy: TranscriptSource, _ transcript: [TranscriptEntry],
                                         _ onSentence: @escaping @MainActor @Sendable (String) -> Void) async throws -> MeetingAnswer)?

    public init(answer: @escaping @Sendable (String, TranscriptSource, [TranscriptEntry]) async throws -> MeetingAnswer,
                speak: @escaping @MainActor @Sendable (String) -> Void,
                stopSpeaking: @escaping @MainActor @Sendable () -> Void,
                isSpeaking: @escaping @MainActor @Sendable () -> Bool,
                onEntry: @escaping @MainActor @Sendable (TranscriptEntry) -> Void = { _ in }) {
        self.answer = answer
        self.speak = speak
        self.stopSpeaking = stopSpeaking
        self.isSpeaking = isSpeaking
        self.onEntry = onEntry
    }
}

/// Live meeting pipeline: capture → VAD segmentation → local Whisper → transcript → wake word →
/// local LLM answer → speech. Also transcribes imported recordings.
@MainActor
@Observable
public final class MeetingSession {
    public enum State: Equatable, Sendable {
        case idle
        case starting(String)
        case listening
        case stopping
        case importing(Double)
        case failed(String)
    }

    public private(set) var state: State = .idle
    public private(set) var meeting: MeetingRecord?
    public private(set) var entries: [TranscriptEntry] = []
    public private(set) var levels: [AudioSource: Float] = [:]
    public private(set) var activeSpeakers: Set<AudioSource> = []
    public private(set) var isAnswering = false
    public private(set) var awaitingQuestion = false
    /// The operator's sentence looked unfinished; waiting for the rest.
    public private(set) var holdingTurn = false
    public private(set) var echoSuppressed = 0
    /// Latest analysed shared-screen frame and its description.
    public private(set) var latestScreen: (jpeg: Data, description: String, at: Date)?
    public private(set) var isAnalysingScreen = false
    /// The most recent request detected (shown as QUESTION DETECTED).
    public private(set) var lastDetectedRequest: (text: String, at: Date)?
    /// Requests waiting to be answered, most urgent first (nothing is skipped or interrupted).
    public private(set) var pendingRequests: [(question: String, source: TranscriptSource, priority: RequestPriority, speak: Bool)] = []
    /// Live agent state for the floating panel.
    public var agentState: AgentState {
        switch state {
        case .listening:
            if isAnswering { return .preparingResponse }
            if let d = lastDetectedRequest, Date().timeIntervalSince(d.at) < 3 { return .questionDetected }
            if isAnalysingScreen { return .analyzing }
            return options.listening.silentByDefault ? .silentObserver : .listening
        case .starting, .stopping, .importing: return .analyzing
        default: return .idle
        }
    }
    private var screenTask: Task<Void, Never>?
    /// Shown when people ask questions without addressing MeetMind.
    public private(set) var wakeWordHint: String?
    private var recentMicTexts: [(text: String, at: Date)] = []
    public private(set) var activeMicrophone: String?
    /// Follow-up questions currently need no wake word.
    public var followUpOpen: Bool { conversation.isFollowUpOpen(for: .you, at: Date()) }
    public private(set) var lastTranscriptionLatencyMs: Double?
    public private(set) var pendingSegments = 0
    public private(set) var notices: [String] = []
    public private(set) var options = MeetingOptions(title: "")

    private let repository: MeetingRepository
    private let whisperProvider: @Sendable () async throws -> WhisperServer
    private let hooks: MeetingHooks
    private var microphone: MicrophoneCapture?
    private var systemAudio: SystemAudioCapture?
    private var captureTasks: [Task<Void, Never>] = []
    private var transcriberTask: Task<Void, Never>?
    private var segmentContinuation: AsyncStream<AudioSegment>.Continuation?
    private var conversation = ConversationController(settings: ListeningSettings())
    private var tickTask: Task<Void, Never>?
    private var enginePlayer: EngineClipPlayer?
    private var guestPlayer: DeviceClipPlayer?
    private var meetingDeviceCapture: MicrophoneCapture?
    /// Name of the device carrying MeetMind's voice into the call (guest mode).
    public private(set) var voiceOutputName: String?
    private let log = Log("meeting")

    public init(repository: MeetingRepository, whisperProvider: @escaping @Sendable () async throws -> WhisperServer, hooks: MeetingHooks) {
        self.repository = repository
        self.whisperProvider = whisperProvider
        self.hooks = hooks
    }

    public var isListening: Bool { state == .listening }
    public var isBusy: Bool {
        switch state {
        case .idle, .failed: false
        default: true
        }
    }

    // MARK: - Live meeting

    public func start(_ options: MeetingOptions) async {
        guard !isBusy else { return }
        guard options.consentConfirmed else {
            state = .failed("Confirm that participants have been told an AI assistant is listening.")
            return
        }
        guard options.captureMeetingAudio || options.captureMicrophone else {
            state = .failed("Select at least one audio source.")
            return
        }
        self.options = options
        conversation = ConversationController(settings: options.listening)
        echoSuppressed = 0
        recentRequests = []
        wakeWordHint = nil
        recentMicTexts = []
        notices = []
        entries = []
        state = .starting("Loading the local speech model…")
        do {
            let whisper = try await whisperProvider()
            let meeting = try await repository.create(title: options.title, mode: options.mode,
                                                      audioSource: describeSources(options), consent: options.consentConfirmed)
            self.meeting = meeting
            startTranscriber(whisper)
            if options.captureMicrophone {
                state = .starting("Starting microphone…")
                guard await AudioPermission.requestMicrophone() else { throw CaptureError.microphoneDenied }
                let mic = MicrophoneCapture()
                let stream = try mic.start(echoCancellation: options.listening.echoCancellation,
                                           deviceUID: options.listening.inputDeviceUID)
                microphone = mic
                activeMicrophone = mic.activeDeviceName
                if options.listening.echoCancellation, !options.isGuestParticipant {
                    let player = EngineClipPlayer(engine: mic.engine)
                    enginePlayer = player
                    hooks.routePlayback(player)
                }
                consume(stream, source: .microphone)
            }
            if options.captureMeetingAudio {
                state = .starting("Starting meeting audio capture…")
                if let uid = options.meetingAudioDeviceUID {
                    let capture = MicrophoneCapture()
                    let stream = try capture.start(echoCancellation: false, deviceUID: uid)
                    meetingDeviceCapture = capture
                    consume(stream, source: .meeting)
                } else {
                    let capture = SystemAudioCapture()
                    let stream = try await capture.start(appBundleID: options.meetingAppBundleID)
                    systemAudio = capture
                    consume(stream, source: .meeting)
                }
            }
            if let uid = options.voiceOutputDeviceUID {
                let player = try DeviceClipPlayer(outputDeviceUID: uid)
                guestPlayer = player
                voiceOutputName = player.deviceName + (options.alsoPlayOnThisMac ? " + this Mac" : "")
                hooks.routePlayback(options.alsoPlayOnThisMac ? MirrorClipPlayer(primary: player, secondary: AudioClipPlayer()) : player)
            }
            if let screen = options.screenSource { startScreenWatch(screen) }
            hooks.meetingStarted(meeting)
            startTicking()
            state = .listening
            log.info("meeting started mode=\(options.mode.rawValue) sources=\(describeSources(options))")
        } catch {
            log.error("meeting start failed: \(error.localizedDescription)")
            await teardown()
            state = .failed(error.localizedDescription)
        }
    }

    public func stop() async {
        guard state == .listening || { if case .starting = state { return true }; return false }() else { return }
        state = .stopping
        await teardown()
        state = .idle
    }

    private func teardown() async {
        tickTask?.cancel()
        tickTask = nil
        screenTask?.cancel()
        screenTask = nil
        isAnalysingScreen = false
        hooks.routePlayback(nil)
        enginePlayer?.detach()
        enginePlayer = nil
        guestPlayer?.shutdown()
        guestPlayer = nil
        voiceOutputName = nil
        microphone?.stop()
        microphone = nil
        meetingDeviceCapture?.stop()
        meetingDeviceCapture = nil
        await systemAudio?.stop()
        systemAudio = nil
        for task in captureTasks { await task.value } // flushes final segments
        captureTasks = []
        segmentContinuation?.finish()
        segmentContinuation = nil
        await transcriberTask?.value
        transcriberTask = nil
        if let meeting {
            try? await repository.end(meeting.id)
            hooks.meetingEnded(meeting, entries)
        }
        pendingRequests = []
        levels = [:]
        activeSpeakers = []
        awaitingQuestion = false
        holdingTurn = false
        activeMicrophone = nil
        log.info("meeting stopped entries=\(entries.count)")
    }

    private func describeSources(_ o: MeetingOptions) -> String {
        var parts: [String] = []
        if o.captureMeetingAudio { parts.append(o.meetingAudioDeviceUID.map { _ in "guest-speaker-cable" } ?? o.meetingAppBundleID ?? "all-computer-audio") }
        if o.captureMicrophone { parts.append("microphone") }
        return parts.joined(separator: "+")
    }

    private func startTranscriber(_ whisper: WhisperServer) {
        let (stream, continuation) = AsyncStream<AudioSegment>.makeStream()
        segmentContinuation = continuation
        transcriberTask = Task { [weak self] in
            for await segment in stream {
                do {
                    let prompt = self?.whisperPrompt
                    let result = try await whisper.transcribe(samples: segment.samples, prompt: prompt)
                    await self?.handleTranscription(segment, result)
                } catch {
                    self?.transcriptionFailed(error)
                }
            }
        }
    }

    private func consume(_ stream: AsyncStream<[Float]>, source: AudioSource) {
        var config = AudioSegmenter.Configuration()
        config.endSilenceMs = Double(options.listening.endOfTurnSilenceMs)
        config.sensitivity = Float(options.listening.vadSensitivity)
        let task = Task.detached { [weak self] in
            var segmenter = AudioSegmenter(source: source, configuration: config)
            var lastLevelUpdate = ContinuousClock.now
            var levelWindowPeak: Float = 0
            var lastLevelLog = ContinuousClock.now
            let started = ContinuousClock.now
            for await chunk in stream {
                let events = segmenter.process(chunk)
                levelWindowPeak = max(levelWindowPeak, segmenter.lastRMS)
                if lastLevelLog.duration(to: .now) > .seconds(15), started.duration(to: .now) < .seconds(120) {
                    Log("capture").info("\(source.rawValue) level: peak frame RMS \(String(format: "%.4f", levelWindowPeak)), noise floor \(String(format: "%.4f", segmenter.currentNoiseFloor))")
                    levelWindowPeak = 0
                    lastLevelLog = .now
                }
                let now = ContinuousClock.now
                if !events.isEmpty || lastLevelUpdate.duration(to: now) > .milliseconds(120) {
                    lastLevelUpdate = now
                    let level = segmenter.lastRMS
                    let speechDuration = segmenter.currentSpeechDuration
                    await self?.handleCapture(source: source, events: events, level: level, speechDuration: speechDuration)
                }
            }
            let tail = segmenter.flush()
            await self?.handleCapture(source: source, events: tail, level: 0, speechDuration: 0)
        }
        captureTasks.append(task)
    }

    private func handleCapture(source: AudioSource, events: [AudioSegmenter.Event], level: Float, speechDuration: TimeInterval) {
        levels[source] = level
        // Barge-in: sustained speech (not a cough or click) stops the agent immediately.
        // In guest mode MeetMind's own voice comes back through the call audio, so only your
        // microphone can interrupt it there.
        if speechDuration * 1_000 >= Double(options.listening.bargeInMinimumMs), options.listening.bargeIn,
           !(options.isGuestParticipant && source == .meeting && options.meetingAudioDeviceUID == nil),
           options.interruptWhenSomeoneSpeaks, options.mode != .listenOnly, hooks.isSpeaking() {
            hooks.stopSpeaking()
            log.info("barge-in by \(source.rawValue) after \(Int(speechDuration * 1_000)) ms")
        }
        for event in events {
            switch event {
            case .speechStarted:
                activeSpeakers.insert(source)
                conversation.speechStarted(source == .microphone ? .you : .meeting, at: Date())
                if source == .meeting { conversation.speechStarted(.you, at: Date()) }
            case .segment(let segment):
                activeSpeakers.remove(source)
                guard segment.duration >= 0.4 else { continue }
                pendingSegments += 1
                segmentContinuation?.yield(segment)
            }
        }
    }

    private func transcriptionFailed(_ error: Error) {
        pendingSegments = max(0, pendingSegments - 1)
        let message = "Transcription error: \(error.localizedDescription)"
        if notices.last != message { notices.append(message) }
        log.warning(message)
    }

    private func handleTranscription(_ segment: AudioSegment, _ result: WhisperTranscription) async {
        pendingSegments = max(0, pendingSegments - 1)
        lastTranscriptionLatencyMs = result.latencyMs
        guard let meeting, !result.text.isEmpty else { return }
        let source: TranscriptSource = switch segment.source {
        case .microphone: .you
        case .meeting: .meeting
        case .file: .file
        }
        if source == .you || options.isGuestParticipant,
           EchoFilter.isLikelyEcho(result.text, recentlySpoken: hooks.recentlySpoken()) {
            echoSuppressed += 1
            log.info("dropped microphone segment that matched the agent's own speech")
            return
        }
        let now = Date()
        recentMicTexts = recentMicTexts.filter { now.timeIntervalSince($0.at) < 8 }
        if source == .you { recentMicTexts.append((result.text, now)) }
        // Your own voice can also reach the computer-audio capture; keep only the microphone copy.
        if source == .meeting, EchoFilter.isLikelyEcho(result.text, recentlySpoken: recentMicTexts.map(\.text)) {
            log.info("dropped computer-audio duplicate of the operator's speech")
            return
        }
        let noSpeech = result.segments.compactMap(\.noSpeechProbability)
        audioAwareness.record(source, text: result.text, noSpeechProbability: noSpeech.isEmpty ? nil : noSpeech.reduce(0, +) / Double(noSpeech.count),
                              durationSeconds: segment.duration, at: now)
        let entry = TranscriptEntry(meetingID: meeting.id, source: source, offset: segment.startTime,
                                    duration: segment.duration, text: result.text)
        entries.append(entry)
        try? await repository.append(entry)
        hooks.onEntry(entry)
        detectQuestion(in: entry)
    }

    // MARK: - Addressing the agent

    private func detectQuestion(in entry: TranscriptEntry) {
        guard options.mode != .listenOnly, entry.source == .you || entry.source == .meeting else { return }
        let actions = conversation.handle(entry.text, from: entry.source, at: Date(), agentSpeaking: hooks.isSpeaking() || isAnswering)
        if actions.contains(where: { if case .suggest = $0 { return true }; return false }) {
            wakeWordHint = "Questions not addressed to MeetMind are answered on screen only. Say “MeetMind, …” to hear the answer, or turn off “Require wake word”."
        }
        apply(actions)
    }

    private func apply(_ actions: [ConversationController.Action]) {
        for action in actions {
            switch action {
            case .ask(let question, let source, let priority):
                lastDetectedRequest = (question, Date())
                enqueue(question, source: source, priority: priority, speak: options.listening.mayVoiceAnswers)
            case .suggest(let question, let source): enqueue(question, source: source, priority: .followUp, speak: false)
            case .waitingForQuestion: break
            case .holdingTurn: break
            case .stop:
                answerToken += 1
                pendingRequests.removeAll()
                hooks.stopSpeaking()
                log.info("stopped speaking on request")
            }
        }
        awaitingQuestion = conversation.isAwaitingQuestion
        holdingTurn = conversation.isHoldingTurn
    }

    // MARK: - Shared screen

    private func startScreenWatch(_ source: ScreenSource) {
        let describe = hooks.describeScreen
        screenTask = Task { [weak self] in
            var detector = ScreenChangeDetector()
            var failures = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                do {
                    guard let frame = try await ScreenSources.capture(source) else { continue }
                    failures = 0
                    guard detector.shouldAnalyse(frame.fingerprint, at: Date()) else { continue }
                    self?.isAnalysingScreen = true
                    let ocr = await Task.detached { ScreenSources.ocr(frame.jpeg) }.value
                    let description = try await describe(frame.jpeg, ocr)
                    await self?.addScreenObservation(jpeg: frame.jpeg, description: description, ocr: ocr)
                } catch {
                    failures += 1
                    if failures == 3 { self?.notices.append("Screen watching paused: \(error.localizedDescription)") }
                }
                self?.isAnalysingScreen = false
            }
        }
    }

    private func addScreenObservation(jpeg: Data, description: String, ocr: String) async {
        // Empty description = not worth recording (video gallery, unchanged content, no vision model).
        let text = description
        guard meeting != nil, !text.isEmpty else { return }
        // Kept silently as context (and in the knowledge base via describeScreen); never added to
        // the visible transcript. The agent describes the screen only when asked.
        latestScreen = (jpeg, text, Date())
        log.info("shared screen analysed (\(text.count) chars)")
    }

    private func startTicking() {
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self else { return }
                self.apply(self.conversation.tick(at: Date()))
            }
        }
    }

    /// Biases transcription toward the agent's name so “Nora, …” is written correctly.
    var whisperPrompt: String {
        var prompt = "Meeting with an AI assistant called \(options.listening.agentName)."
        if !options.vocabulary.isEmpty { prompt += " Topics: " + options.vocabulary.prefix(20).joined(separator: ", ") + "." }
        return prompt
    }

    /// Silent observation on/off during a meeting: when on, answers are text only (never spoken).
    public func setSilentMode(_ on: Bool) {
        options.listening.textOnlyResponses = on
        conversation.settings = options.listening
        if on { hooks.stopSpeaking() }
    }

    /// Speaks a fixed sentence through the current output (checks the voice reaches the call).
    public func testVoice() {
        let name = options.listening.agentName
        hooks.speak(options.isGuestParticipant
            ? "Hello everyone, this is \(name), the AI assistant. If you can hear me, the voice is working."
            : "This is \(name). If you can hear me, the voice is working.")
    }

    /// A question typed by the operator; answered with the live meeting as context.
    /// - Parameter speak: whether the answer is spoken (the user explicitly requested voice).
    public func ask(_ question: String, speak: Bool = false) {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        enqueue(q, source: .you, priority: .userRequest, speak: speak && options.listening.voiceResponses)
    }

    private var recentRequests: [(question: String, at: Date)] = []
    /// Incremented when an answer must be abandoned (explicit stop): late sentences are dropped.
    private var answerToken = 0
    /// How well each source's voice is actually received (for “Can you hear me?”).
    private var audioAwareness = AudioAwareness()
    private var socialVariant = 0

    /// Queues a request; the most urgent one is answered next. The same request heard twice within
    /// 30 s (microphone + computer audio, or a repeated question) is answered only once.
    private func enqueue(_ question: String, source: TranscriptSource, priority: RequestPriority, speak: Bool) {
        let now = Date()
        recentRequests.removeAll { now.timeIntervalSince($0.at) > 30 }
        if priority != .userRequest, recentRequests.contains(where: { EchoFilter.isSameRequest($0.question, question) }) {
            log.info("ignored duplicate request")
            return
        }
        recentRequests.append((question, now))
        guard !pendingRequests.contains(where: { $0.question.lowercased() == question.lowercased() }) else { return }
        pendingRequests.append((question, source, priority, speak))
        pendingRequests.sort { $0.priority < $1.priority }
        processNextRequest()
    }

    private func processNextRequest() {
        guard !isAnswering, !pendingRequests.isEmpty else { return }
        let next = pendingRequests.removeFirst()
        answer(next.question, from: next.source, speak: next.speak)
    }

    private func answer(_ question: String, from source: TranscriptSource, speak: Bool = true) {
        isAnswering = true
        // Social exchanges ("Can you hear me?", "Are you with us?") get an instant, natural reply
        // based on what the agent actually receives — no model call, no technical disclaimers.
        let intent = ConversationalIntentClassifier.classify(question)
        if intent.isSocial, let quick = SocialResponder.reply(to: intent, hearing: audioAwareness.quality(for: source, at: Date()), variant: socialVariant) {
            socialVariant += 1
            Task { [weak self] in
                await self?.deliver(MeetingAnswer(text: quick), speak: speak)
                self?.conversation.agentAnswered(source, at: Date())
                self?.processNextRequest()
            }
            return
        }
        let transcript = entries
        let hooks = self.hooks
        answerToken += 1
        let token = answerToken
        let stream = speak && options.mode != .listenOnly ? hooks.streamAnswer : nil
        Task { [weak self] in
            do {
                var reply: MeetingAnswer
                if let stream {
                    reply = try await stream(question, source, transcript) { [weak self] sentence in
                        guard let self, self.answerToken == token else { return }
                        self.hooks.speak(sentence)
                    }
                } else {
                    reply = try await hooks.answer(question, source, transcript)
                }
                let cancelled = self?.answerToken != token
                if cancelled { reply.spokenDuringGeneration = true }   // record it, but say nothing more
                await self?.deliver(reply, speak: speak)
                if !cancelled { self?.conversation.agentAnswered(source, at: Date()) }
            } catch {
                self?.answerFailed(error)
            }
            self?.processNextRequest()
        }
    }

    private func deliver(_ reply: MeetingAnswer, speak: Bool = true) async {
        isAnswering = false
        guard !reply.text.isEmpty else { return }
        let offset = meeting.map { Date().timeIntervalSince($0.startedAt) } ?? 0
        if let meeting {
            var shown = reply.sources.isEmpty ? reply.text : reply.text + "\n\nConsulted: " + reply.sources.joined(separator: "; ")
            if !speak { shown += "\n\n(Shown on screen only — not spoken.)" }
            let entry = TranscriptEntry(meetingID: meeting.id, source: .agent, offset: offset, duration: 0, text: shown)
            entries.append(entry)
            try? await repository.append(entry)
        }
        if speak, options.mode != .listenOnly, !reply.spokenDuringGeneration { hooks.speak(reply.text) }
    }

    private func answerFailed(_ error: Error) {
        isAnswering = false
        notices.append("Could not answer: \(error.localizedDescription)")
    }

    // MARK: - Imported recordings

    /// Transcribes an audio file entirely on this Mac and stores it as a meeting.
    public func importRecording(_ url: URL) async {
        guard !isBusy else { return }
        state = .starting("Loading the local speech model…")
        notices = []
        entries = []
        do {
            let whisper = try await whisperProvider()
            state = .importing(0)
            let samples = try await Task.detached { try AudioFileReader.readSamples(from: url) }.value
            var config = AudioSegmenter.Configuration()
            config.maxSegmentSeconds = 28
            config.endSilenceMs = 500
            var segmenter = AudioSegmenter(source: .file, configuration: config)
            var segments: [AudioSegment] = []
            let chunk = 16_000
            var i = 0
            while i < samples.count {
                for case .segment(let s) in segmenter.process(Array(samples[i..<min(i + chunk, samples.count)])) { segments.append(s) }
                i += chunk
            }
            for case .segment(let s) in segmenter.flush() { segments.append(s) }

            let meeting = try await repository.create(title: url.deletingPathExtension().lastPathComponent, mode: .listenOnly,
                                                      audioSource: "file:\(url.lastPathComponent)", consent: true, kind: "import")
            self.meeting = meeting
            options = MeetingOptions(title: meeting.title)
            for (index, segment) in segments.enumerated() {
                let result = try await whisper.transcribe(samples: segment.samples)
                lastTranscriptionLatencyMs = result.latencyMs
                if !result.text.isEmpty {
                    let entry = TranscriptEntry(meetingID: meeting.id, source: .file, offset: segment.startTime,
                                                duration: segment.duration, text: result.text)
                    entries.append(entry)
                    try await repository.append(entry)
                    hooks.onEntry(entry)
                }
                state = .importing(Double(index + 1) / Double(max(segments.count, 1)))
            }
            try await repository.end(meeting.id)
            log.info("imported recording segments=\(segments.count) entries=\(entries.count)")
            state = .idle
        } catch {
            state = .failed(error.localizedDescription)
        }
    }
}
