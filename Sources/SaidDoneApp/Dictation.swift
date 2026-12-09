import AppKit
import Observation
import os
import SaidDoneCore
import SaidDoneEngines

/// What the voice bar shows after a job, for a few seconds.
enum Notice: Equatable {
    /// The text is on the clipboard instead: nowhere to paste, the user switched apps, or no Accessibility.
    case copied
    case nothingHeard
    case failed(Failure, entry: JobID, transcript: String?)
    case retryUnavailable
    case setupNeeded(Issue)
    case microphoneFailed(CaptureError)
    /// The chosen microphone isn't connected; the default one was used.
    case microphoneMissing(String)
    case learned([String])

    var lasts: Duration {
        switch self {
        case .failed, .setupNeeded: .seconds(10)
        case .learned: .seconds(5)
        default: .seconds(3)
        }
    }
}

/// Carries out the session machine's effects: records, runs jobs in order, and delivers each result. Decisions live
/// in Core (`SessionMachine`, `Pipeline`, `Prompts`); this type only does what they say.
@MainActor @Observable
final class Dictation {
    enum Phase: Equatable {
        case idle
        case recording(Mode, RecordingStyle, since: Date)
        case processing(Stage)
    }

    private(set) var phase: Phase = .idle
    /// Recordings waiting behind the job being processed.
    private(set) var waiting = 0
    private(set) var notice: Notice?
    /// Esc means something while a recording or a job is live.
    var isBusy: Bool { machine.isBusy }

    static let longestRecording: Duration = .seconds(600)

    private var machine = SessionMachine(makeJobID: UUID.init)
    private var stage: Stage?
    @ObservationIgnored private var jobs: [JobID: Job] = [:]
    @ObservationIgnored private var cancelled: Set<JobID> = []
    typealias ContextCapture = @Sendable (String?, String?, pid_t?, ScreenContextMode) async -> ActiveContext

    @ObservationIgnored private var running: (id: JobID, task: Task<Void, Never>)?
    @ObservationIgnored private var streamingAnswerJobID: JobID?
    @ObservationIgnored private var selection: (recording: RecordingID, task: Task<String, Never>)?
    @ObservationIgnored private var contextCapture: (recording: RecordingID, task: Task<ActiveContext, Never>)?
    @ObservationIgnored private var liveRecording: (
        recording: RecordingID,
        setup: EngineSetup,
        proxy: Proxy?,
        bridge: SampleStreamBridge,
        task: Task<LiveSessionResult?, Never>
    )?
    @ObservationIgnored private var pendingAskSelections: [JobID: Task<String, Never>] = [:]
    @ObservationIgnored private var startRecordingTask: Task<Void, Never>?
    @ObservationIgnored private var longestRecordingTask: Task<Void, Never>?
    @ObservationIgnored private var muteTask: Task<Void, Never>?
    @ObservationIgnored private var mute: MuteToken?
    @ObservationIgnored private var inbox: [SessionEvent] = []
    @ObservationIgnored private var draining = false
    @ObservationIgnored private var noticeGeneration = 0
    @ObservationIgnored private var corrections: CorrectionWatcher?
    @ObservationIgnored private var lastLearnedUndo: LearnedUndo?

    private struct LearnedUndo {
        let addedIDs: [Term.ID]
        let previousMisheard: [Term.ID: [String]]
    }

    private struct LiveSessionResult: Sendable {
        let session: any TranscriptionSession
        let pumpTask: Task<Void, Never>
    }

    private struct DrainedTranscriptionSession: TranscriptionSession {
        let live: LiveSessionResult

        func feed(_ samples: [Float]) async {
            await live.session.feed(samples)
        }

        func finish() async throws(EngineError) -> String {
            if Task.isCancelled {
                live.pumpTask.cancel()
                await live.session.cancel()
                throw .cancelled
            }
            await live.pumpTask.value
            if Task.isCancelled {
                await live.session.cancel()
                throw .cancelled
            }
            return try await live.session.finish()
        }

        func cancel() async {
            live.pumpTask.cancel()
            await live.session.cancel()
        }
    }

    private final class SampleStreamBridge: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (sent: 0, closed: false))
        private let continuation: AsyncStream<[Float]>.Continuation

        init(continuation: AsyncStream<[Float]>.Continuation) {
            self.continuation = continuation
        }

        func emit(_ chunk: [Float]) {
            guard !chunk.isEmpty else { return }
            state.withLock { s in
                guard !s.closed else { return }
                s.sent += chunk.count
                continuation.yield(chunk)
            }
        }

        func closeAndFlush(allSamples: [Float]) {
            state.withLock { s in
                guard !s.closed else { return }
                s.closed = true
                if s.sent < allSamples.count {
                    continuation.yield(Array(allSamples[s.sent...]))
                    s.sent = allSamples.count
                }
                continuation.finish()
            }
        }

        func cancel() {
            state.withLock { s in
                guard !s.closed else { return }
                s.closed = true
                continuation.finish()
            }
        }
    }

    private struct Job {
        let audio: AudioSamples
        let request: Request
        /// The app the recording was made in; the result is pasted only if it is still frontmost.
        let app: String?
        /// The browser tab's address when known upfront (retry), or resolved concurrently via `siteTask` while ASR runs.
        let site: String?
        let siteTask: Task<String?, Never>?
        let contextTask: Task<ActiveContext, Never>?
        /// Concurrent history row + audio persistence; always awaited before `history.close`.
        let historyOpenTask: Task<Void, Never>?
        let liveSessionTask: Task<LiveSessionResult?, Never>?
        let liveSetup: EngineSetup?
        let liveProxy: Proxy?
    }

    private let settings: SettingsStore
    private let vault: Vault
    private let dictionary: DictionaryStore
    private let history: HistoryStore
    private let engines: Engines
    private let recorder: Recorder
    private let inserter: Inserter
    private let answers: AnswerPanel
    private let setup: SetupStatus
    private let contextProbe: ContextCapture

    init(settings: SettingsStore, vault: Vault, dictionary: DictionaryStore, history: HistoryStore, engines: Engines,
         recorder: Recorder, inserter: Inserter, answers: AnswerPanel, setup: SetupStatus,
         contextProbe: @escaping ContextCapture = { appName, bundleID, pid, mode in
             ContextProbe.captureOffMain(appName: appName, bundleID: bundleID, pid: pid, mode: mode)
         }) {
        self.settings = settings
        self.vault = vault
        self.dictionary = dictionary
        self.history = history
        self.engines = engines
        self.recorder = recorder
        self.inserter = inserter
        self.answers = answers
        self.setup = setup
        self.contextProbe = contextProbe
        corrections = CorrectionWatcher { [weak self] in self?.learn($0) }
        answers.onCopiedFallback = { [weak self] in self?.show(.copied) }
        answers.onUserClose = { [weak self] in self?.dismissStreamingAnswer() }
    }

    /// The single consumer of hotkey gestures, in order.
    func run(_ gestures: AsyncStream<Gesture>) async {
        for await gesture in gestures {
            if case .escape = gesture, !machine.isBusy {
                answers.dismiss()
                continue
            }
            raise(.gesture(gesture))
        }
    }

    func start(_ mode: Mode) { raise(.start(mode)) }
    func finish() { raise(.finish) }
    func cancel() { raise(.cancel) }
    func dismissNotice() { notice = nil }

    func undoLastLearned() {
        guard let undo = lastLearnedUndo else { return }
        lastLearnedUndo = nil
        for id in undo.addedIDs {
            dictionary.lexicon.remove(id)
        }
        for (id, previous) in undo.previousMisheard {
            if let index = dictionary.lexicon.terms.firstIndex(where: { $0.id == id }) {
                dictionary.lexicon.terms[index].misheard = previous
            }
        }
        if case .learned = notice { notice = nil }
    }

    /// Runs a History entry again with today's engines. The result is pasted only if its app is still frontmost,
    /// otherwise copied. The tone is picked from the tab that is frontmost now, not the one back then.
    func retry(_ id: JobID) {
        Task {
            guard let (entry, audio) = await history.reopen(id) else { return show(.retryUnavailable) }
            let frontmost = NSWorkspace.shared.frontmostApplication
            let app = frontmost?.bundleIdentifier
            let pid = frontmost?.processIdentifier
            let siteTask: Task<String?, Never>?
            if entry.app == app, !settings.prefs.personalization.toneBySite.isEmpty, BrowserSite.isSupportedBrowser(app) {
                siteTask = Task.detached(priority: .userInitiated) {
                    BrowserSite.urlOffMain(frontmost: app, pid: pid)
                }
            } else {
                siteTask = nil
            }
            jobs[id] = Job(audio: audio, request: entry.request, app: entry.app, site: nil,
                           siteTask: siteTask, contextTask: nil, historyOpenTask: nil,
                           liveSessionTask: nil, liveSetup: nil, liveProxy: nil)
            raise(.retry(id))
        }
    }

    // MARK: - Effects

    /// Events raised while effects run are queued and handled after the current batch, so an effect never sees a
    /// machine state newer than the one that produced it.
    private func raise(_ event: SessionEvent) {
        inbox.append(event)
        guard !draining else { return }
        draining = true
        while !inbox.isEmpty {
            for effect in machine.handle(inbox.removeFirst()) { perform(effect) }
        }
        draining = false
        updatePhase()
    }

    private func perform(_ effect: SessionEffect) {
        switch effect {
        case let .beginRecording(id, mode):
            begin(id, mode)
        case let .changeMode(id, mode):
            if mode == .ask, selection?.recording != id { captureSelection(for: id) }
        case .styleDecided:
            break
        case let .endRecording(id, mode, job):
            end(id, mode, job)
        case let .discardRecording(id):
            cancelRecordingTimers()
            recorder.discard()
            restoreOutput()
            if selection?.recording == id { selection?.task.cancel() }
            selection = nil
            cancelContextCapture(for: id)
            cancelLiveRecording(for: id)
        case let .runJob(id):
            if cancelled.remove(id) != nil {
                if let job = jobs[id] {
                    jobs[id]?.siteTask?.cancel()
                    jobs[id]?.contextTask?.cancel()
                    cancelJobLiveSession(job.liveSessionTask)
                    jobs[id] = nil
                    let retention = settings.prefs.historyRetention
                    let history = self.history
                    Task {
                        await job.historyOpenTask?.value
                        await history.close(id, transcript: nil, outcome: .failed(.cancelled), retention: retention)
                    }
                }
                raise(.jobEnded(id))
            } else {
                running = (id, Task { await execute(id) })
            }
        case let .cancelJob(id):
            if running?.id == id {
                if streamingAnswerJobID == id {
                    streamingAnswerJobID = nil
                    if answers.current?.isStreaming == true { answers.dismiss() }
                }
                cancelled.insert(id)
                running?.task.cancel()
            } else {
                cancelled.insert(id)
                pendingAskSelections.removeValue(forKey: id)?.cancel()
                jobs[id]?.siteTask?.cancel()
                jobs[id]?.contextTask?.cancel()
                cancelJobLiveSession(jobs[id]?.liveSessionTask)
            }
        }
    }

    private func begin(_ id: RecordingID, _ mode: Mode) {
        if let issue = setup.recordingBlocker {
            raise(.captureFailed(id))
            return show(.setupNeeded(issue))
        }
        notice = nil
        answers.dismiss()
        corrections?.stop()
        // A microphone that vanishes mid-recording (AirPods in the case, a USB interface unplugged) ends the
        // recording with the speech already captured.
        recorder.onCaptureLost = { [weak self] in self?.raise(.finish) }
        if mode == .ask { captureSelection(for: id) }
        let beginPrefs = settings.prefs
        if beginPrefs.allowsScreenContext {
            startContextCapture(for: id, mode: beginPrefs.screenContext)
        } else {
            contextCapture?.task.cancel()
            contextCapture = nil
        }
        // A hands-free recording the user forgot about ends by itself.
        longestRecordingTask?.cancel()
        longestRecordingTask = Task { [weak self] in
            try? await Task.sleep(for: Self.longestRecording)
            guard let self, !Task.isCancelled else { return }
            if self.machine.recording?.id == id { self.raise(.finish) }
        }
        let setup = EngineSetup(settings.prefs, key: vault.key)
        let runtimeProxy = settings.prefs.proxy
        Task { await engines.prewarm(setup, runtimeProxy: runtimeProxy) }

        cancelLiveRecording()
        let onSamples: (@Sendable ([Float]) -> Void)?
        if let warm = engines.cachedReadyPipeline(for: setup, runtimeProxy: runtimeProxy),
           let streaming = warm.transcriber as? any StreamingTranscriber {
            let (stream, continuation) = AsyncStream.makeStream(of: [Float].self)
            let bridge = SampleStreamBridge(continuation: continuation)
            let pendingContextTask = contextCapture?.recording == id ? contextCapture?.task : nil
            let language = beginPrefs.spokenLanguage.language
            let lexiconHints = dictionary.lexicon.recognitionHints()
            let startTask = Task<LiveSessionResult?, Never> {
                var entities: [String] = []
                if let pendingContextTask,
                   let captured = await Deadline.race(.milliseconds(80), { await pendingContextTask.value }) {
                    entities = captured.entities
                }
                guard !Task.isCancelled else { return nil }
                let vocabulary = Pipeline.mergedVocabulary(lexicon: lexiconHints, entities: entities)
                let hints = RecognitionHints(language: language, vocabulary: vocabulary)
                do {
                    let session = try await streaming.startSession(hints: hints)
                    if Task.isCancelled {
                        await session.cancel()
                        return nil
                    }
                    let pumpTask = Task {
                        for await chunk in stream {
                            if Task.isCancelled { break }
                            await session.feed(chunk)
                        }
                    }
                    return LiveSessionResult(session: session, pumpTask: pumpTask)
                } catch {
                    return nil
                }
            }
            liveRecording = (id, setup, runtimeProxy, bridge, startTask)
            onSamples = { chunk in bridge.emit(chunk) }
        } else {
            onSamples = nil
        }

        let choice = settings.prefs.microphone
        // The microphone opens off the main actor. Waiting here used to freeze launch: AirPods make
        // AVAudioEngine.inputNode block until the main run loop answers, and this call was that run loop.
        startRecordingTask?.cancel()
        startRecordingTask = Task {
            guard !Task.isCancelled, machine.recording?.id == id else { return }
            do {
                let substituted = try await recorder.start(choice, onSamples: onSamples)
                guard !Task.isCancelled, machine.recording?.id == id else {
                    if machine.recording == nil,
                       recorder.state == .recording || recorder.state == .starting(.recording) {
                        recorder.discard()
                    }
                    cancelLiveRecording(for: id)
                    return
                }
                if substituted, case let .device(_, name) = choice { show(.microphoneMissing(name)) }
            } catch let error as CaptureError {
                guard !Task.isCancelled, machine.recording?.id == id else { return }
                cancelRecordingTimers()
                cancelContextCapture(for: id)
                cancelLiveRecording(for: id)
                raise(.captureFailed(id))
                return show(.microphoneFailed(error))
            } catch {
                guard !Task.isCancelled, machine.recording?.id == id else { return }
                cancelRecordingTimers()
                cancelContextCapture(for: id)
                cancelLiveRecording(for: id)
                raise(.captureFailed(id))
                return show(.microphoneFailed(.engineFailed))
            }
            let playSounds = settings.prefs.sounds
            if playSounds { Sounds.start.play() }
            if settings.prefs.muteWhileRecording {
                if playSounds {
                    // After the start chime, which plays through the output being muted.
                    muteTask?.cancel()
                    muteTask = Task { [weak self] in
                        try? await Task.sleep(for: .milliseconds(350))
                        guard let self, !Task.isCancelled else { return }
                        if self.machine.recording?.id == id, self.mute == nil { self.mute = MuteToken.muteOutput() }
                    }
                } else if mute == nil {
                    mute = MuteToken.muteOutput()
                }
            }
        }
    }

    private func end(_ id: RecordingID, _ mode: Mode, _ job: JobID) {
        cancelRecordingTimers()
        let audio = recorder.stop()
        restoreOutput()
        let frontmost = NSWorkspace.shared.frontmostApplication
        let app = frontmost?.bundleIdentifier
        let pid = frontmost?.processIdentifier
        let pendingSelection = selection?.recording == id ? selection?.task : nil
        selection = nil
        let pendingContext = contextCapture?.recording == id ? contextCapture?.task : nil
        contextCapture = nil
        let pendingLive = liveRecording?.recording == id ? liveRecording : nil
        if liveRecording?.recording == id { liveRecording = nil }
        guard !audio.isEffectivelySilent else {
            pendingSelection?.cancel()
            pendingContext?.cancel()
            pendingLive?.bridge.cancel()
            cancelJobLiveSession(pendingLive?.task)
            log.error("recorder: no speech captured, \(audio.duration, privacy: .public)s peak \(audio.peakRMS, privacy: .public)")
            raise(.jobDropped(job))
            return show(.nothingHeard)
        }
        pendingLive?.bridge.closeAndFlush(allSamples: audio.samples)
        let prefs = settings.prefs
        let siteTask: Task<String?, Never>?
        if !prefs.personalization.toneBySite.isEmpty, BrowserSite.isSupportedBrowser(app), pendingContext == nil {
            siteTask = Task.detached(priority: .userInitiated) {
                BrowserSite.urlOffMain(frontmost: app, pid: pid)
            }
        } else {
            siteTask = nil
        }
        let target = prefs.translationTarget
        let submit: (Request) -> Void = { request in
            if self.cancelled.remove(job) != nil {
                siteTask?.cancel()
                pendingContext?.cancel()
                self.cancelJobLiveSession(pendingLive?.task)
                self.raise(.jobDropped(job))
                return
            }
            let entry = HistoryEntry(id: job, created: .now, request: request, app: app,
                                     audioSeconds: audio.duration, hasAudio: false)
            let history = self.history
            let openTask = Task.detached(priority: .utility) {
                await history.openPendingWithAudio(entry, audio: audio)
            }
            self.jobs[job] = Job(audio: audio, request: request, app: app, site: nil,
                                 siteTask: siteTask, contextTask: pendingContext, historyOpenTask: openTask,
                                 liveSessionTask: pendingLive?.task, liveSetup: pendingLive?.setup,
                                 liveProxy: pendingLive?.proxy)
            self.raise(.jobReady(job))
        }
        switch mode {
        case .dictation:
            submit(.dictate)
        case .translation:
            submit(.translate(to: target))
        case .ask:
            guard let pendingSelection else {
                submit(.ask(selection: ""))
                return
            }
            pendingAskSelections[job] = pendingSelection
            Task {
                defer { pendingAskSelections[job] = nil }
                let selected = await pendingSelection.value
                if cancelled.remove(job) != nil {
                    siteTask?.cancel()
                    pendingContext?.cancel()
                    cancelJobLiveSession(pendingLive?.task)
                    return raise(.jobDropped(job))
                }
                submit(.ask(selection: selected))
            }
        }
    }

    private func execute(_ id: JobID) async {
        var liveSessionConsumed = false
        defer {
            if !liveSessionConsumed {
                cancelJobLiveSession(jobs[id]?.liveSessionTask)
            }
            jobs[id]?.siteTask?.cancel()
            jobs[id]?.contextTask?.cancel()
            jobs[id] = nil
            cancelled.remove(id)
            if streamingAnswerJobID == id { streamingAnswerJobID = nil }
            running = nil
            stage = nil
            raise(.jobEnded(id))
        }
        guard let job = jobs[id] else { return }
        let prefs = settings.prefs
        if cancelled.remove(id) != nil || Task.isCancelled {
            await job.historyOpenTask?.value
            await history.close(id, transcript: nil, outcome: .failed(.cancelled), retention: prefs.historyRetention)
            return
        }
        if vault.state == .loading {
            setStage(.preparing, for: id)
            await vault.loaded()
            if cancelled.remove(id) != nil || Task.isCancelled {
                await job.historyOpenTask?.value
                await history.close(id, transcript: nil, outcome: .failed(.cancelled), retention: prefs.historyRetention)
                return
            }
        }
        let setup = EngineSetup(prefs, key: vault.key)
        let personalization = prefs.personalization
        let jobApp = job.app
        let siteTask = job.siteTask
        let contextTask = job.contextTask
        let allowContext = prefs.allowsScreenContext
        if !allowContext, siteTask == nil, personalization.toneBySite.isEmpty {
            contextTask?.cancel()
        }
        let resolveContext: (@Sendable () async -> ActiveContext?)? = if allowContext, let contextTask {
            {
                let captured = await contextTask.value
                return captured.isEmpty ? nil : captured
            }
        } else {
            nil
        }
        let resolveTone: (@Sendable () async -> String?)? = if let siteTask {
            {
                let resolvedSite = await siteTask.value
                return personalization.tone(for: jobApp, site: resolvedSite)
            }
        } else if let contextTask, !personalization.toneBySite.isEmpty {
            {
                let captured = await contextTask.value
                return personalization.tone(for: jobApp, site: captured.siteDomain)
            }
        } else {
            nil
        }
        let initialTone = resolveTone == nil ? personalization.tone(for: jobApp, site: job.site) : nil
        let context = JobContext(language: prefs.spokenLanguage.language, profile: personalization.profile,
                                 tone: initialTone, lexicon: dictionary.lexicon)
        var transcript: String?
        let outcome: Outcome
        var failedNotice: Notice?
        do throws(PipelineFailure) {
            let pipeline: Pipeline
            if let warm = engines.cachedReadyPipeline(for: setup, runtimeProxy: prefs.proxy) {
                pipeline = warm
                setStage(.transcribing, for: id)
                if setup.speech.engine.localModel != nil || setup.ai.engine.isLocal {
                    let engines = self.engines
                    Task.detached(priority: .utility) { await engines.touchIdleTimer() }
                }
            } else {
                setStage(.preparing, for: id)
                do {
                    pipeline = try await engines.preparedPipeline(for: setup, runtimeProxy: prefs.proxy)
                } catch {
                    throw PipelineFailure(reason: Failure(error), stage: .preparing, transcript: nil)
                }
            }
            let onPartialAnswer: (@Sendable (String, String) -> Void)?
            if case .ask = job.request {
                streamingAnswerJobID = id
                onPartialAnswer = { [weak self] question, partial in
                    Task { @MainActor [weak self] in
                        guard let self, self.streamingAnswerJobID == id,
                              let running = self.running, running.id == id,
                              !running.task.isCancelled, !self.cancelled.contains(id)
                        else { return }
                        self.answers.showStreaming(question: question, text: partial)
                    }
                }
            } else {
                onPartialAnswer = nil
            }
            var activeLiveSession: (any TranscriptionSession)?
            if let liveTask = job.liveSessionTask {
                if job.liveSetup == setup, job.liveProxy == prefs.proxy {
                    if let live = await liveTask.value {
                        liveSessionConsumed = true
                        if cancelled.contains(id) || Task.isCancelled {
                            live.pumpTask.cancel()
                            await live.session.cancel()
                            throw PipelineFailure(reason: .cancelled, stage: .transcribing, transcript: nil)
                        }
                        activeLiveSession = DrainedTranscriptionSession(live: live)
                    } else {
                        liveSessionConsumed = true
                    }
                } else {
                    liveSessionConsumed = true
                    cancelJobLiveSession(liveTask)
                }
            }
            let result = try await pipeline.run(job.audio, job.request, context,
                                                budget: Self.aiBudget(for: setup, audio: job.audio.length,
                                                                      request: job.request),
                                                resolveTone: resolveTone,
                                                resolveContext: resolveContext,
                                                onPartialAnswer: onPartialAnswer,
                                                liveSession: activeLiveSession) { stage in
                Task { @MainActor [weak self] in self?.setStage(stage, for: id) }
            }
            let wasStreamingAnswer = (streamingAnswerJobID == id)
            if wasStreamingAnswer { streamingAnswerJobID = nil }
            if cancelled.remove(id) != nil || Task.isCancelled {
                if wasStreamingAnswer || answers.current?.isStreaming == true { answers.dismiss() }
                throw PipelineFailure(reason: .cancelled, stage: stage ?? .polishing, transcript: result.transcript)
            }
            transcript = result.transcript
            outcome = deliver(result.output, question: result.transcript, for: job)
            if wasStreamingAnswer, answers.current?.isStreaming == true {
                answers.dismiss()
            }
            await job.historyOpenTask?.value
            if outcome.text != nil {
                await history.recordUsage(result.transcript, spokenSeconds: job.audio.duration)
            }
        } catch {
            if streamingAnswerJobID == id || answers.current?.isStreaming == true {
                if streamingAnswerJobID == id { streamingAnswerJobID = nil }
                answers.dismiss()
            }
            let wasCancelled = cancelled.remove(id) != nil || Task.isCancelled || error.reason == .cancelled
            transcript = error.transcript
            outcome = .failed(wasCancelled ? .cancelled : error.reason)
            if !wasCancelled {
                if prefs.sounds { Sounds.failed.play() }
                failedNotice = .failed(error.reason, entry: id, transcript: error.transcript)
            }
            await job.historyOpenTask?.value
        }
        await history.close(id, transcript: transcript, outcome: outcome, retention: prefs.historyRetention)
        if let failedNotice {
            show(failedNotice)
        }
    }

    private func deliver(_ output: Output, question: String, for job: Job) -> Outcome {
        switch output {
        case let .insert(text), let .replaceSelection(text):
            let kind: Delivery = if case .replaceSelection = output { .replacedSelection } else { .inserted }
            let sameApp = job.app == nil || NSWorkspace.shared.frontmostApplication?.bundleIdentifier == job.app
            if sameApp {
                if inserter.paste(text) == .pasted {
                    if settings.prefs.learnFromCorrections { corrections?.watch(inserted: text) }
                    if settings.prefs.sounds { Sounds.done.play() }
                    return .delivered(text, kind)
                }
                show(.copied)
                return .delivered(text, .copied)
            }
            inserter.copy(text)
            show(.copied)
            return .delivered(text, .copied)
        case let .answer(text):
            answers.show(question: question, answer: text)
            return .delivered(text, .answered)
        case let .open(url):
            NSWorkspace.shared.open(url)
            return .delivered(url.absoluteString, .opened)
        case .nothing(.noSpeech):
            show(.nothingHeard)
            return .nothingSaid
        case .nothing(.nothingSaid):
            return .nothingSaid
        }
    }

    // MARK: - Helpers

    static func aiBudget(for setup: EngineSetup, audio: Duration, request: Request) -> Duration {
        Budget.ai(local: setup.ai.engine.isLocal, audio: audio, request: request)
    }

    private func dismissStreamingAnswer() {
        guard let id = streamingAnswerJobID else { return }
        streamingAnswerJobID = nil
        if running?.id == id {
            cancelled.insert(id)
            running?.task.cancel()
        }
    }

    private func captureSelection(for id: RecordingID) {
        selection?.task.cancel()
        selection = (id, Task { await inserter.selectedText() })
    }

    private func startContextCapture(for id: RecordingID, mode: ScreenContextMode) {
        contextCapture?.task.cancel()
        let frontmost = NSWorkspace.shared.frontmostApplication
        let appName = frontmost?.localizedName
        let bundleID = frontmost?.bundleIdentifier
        let pid = frontmost?.processIdentifier
        let probe = contextProbe
        contextCapture = (id, Task.detached(priority: .userInitiated) {
            await probe(appName, bundleID, pid, mode)
        })
    }

    private func cancelContextCapture(for id: RecordingID) {
        if contextCapture?.recording == id {
            contextCapture?.task.cancel()
            contextCapture = nil
        }
    }

    private func cancelLiveRecording(for id: RecordingID? = nil) {
        guard let live = liveRecording, id == nil || live.recording == id else { return }
        liveRecording = nil
        live.bridge.cancel()
        cancelJobLiveSession(live.task)
    }

    private func cancelJobLiveSession(_ task: Task<LiveSessionResult?, Never>?) {
        guard let task else { return }
        task.cancel()
        Task {
            if let started = await task.value {
                started.pumpTask.cancel()
                await started.session.cancel()
            }
        }
    }

    private func cancelRecordingTimers() {
        startRecordingTask?.cancel()
        startRecordingTask = nil
        longestRecordingTask?.cancel()
        longestRecordingTask = nil
        muteTask?.cancel()
        muteTask = nil
    }

    private func restoreOutput() {
        muteTask?.cancel()
        muteTask = nil
        mute?.restore()
        mute = nil
    }

    /// Stage reports hop to the main actor, so one can arrive after its job ended; only the running job's count.
    private func setStage(_ stage: Stage, for id: JobID) {
        guard running?.id == id, self.stage != stage else { return }
        self.stage = stage
        updatePhase()
    }

    /// A finished recording shows as processing from the moment it ends, while it is still being saved, so the bar
    /// doesn't blink out between the two.
    private func updatePhase() {
        if let recording = machine.recording {
            let since = if case let .recording(_, _, existing) = phase { existing } else { Date.now }
            phase = .recording(recording.mode, recording.style, since: since)
        } else if !machine.jobs.isEmpty {
            phase = .processing(stage ?? .preparing)
        } else {
            phase = .idle
        }
        waiting = max(0, machine.jobs.count - 1)
    }

    func learn(_ corrections: [Correction]) {
        let before = Dictionary(uniqueKeysWithValues: dictionary.lexicon.terms.map { ($0.id, $0) })
        let learned = dictionary.lexicon.learn(corrections, at: .now)
        guard !learned.isEmpty else { return }
        var addedIDs: [Term.ID] = []
        var previousMisheard: [Term.ID: [String]] = [:]
        for term in learned {
            if let existing = before[term.id] {
                previousMisheard[term.id] = existing.misheard
            } else {
                addedIDs.append(term.id)
            }
        }
        lastLearnedUndo = LearnedUndo(addedIDs: addedIDs, previousMisheard: previousMisheard)
        show(.learned(learned.map(\.text)))
    }

    private func show(_ notice: Notice) {
        self.notice = notice
        noticeGeneration += 1
        let generation = noticeGeneration
        Task {
            try? await Task.sleep(for: notice.lasts)
            if generation == noticeGeneration { self.notice = nil }
        }
    }
}

/// The Ask Anything answer, shown in a floating panel that never takes focus from the user's app.
@MainActor @Observable
final class AnswerPanel {
    struct Answer: Equatable {
        let question: String
        let text: String
        let isStreaming: Bool

        init(question: String, text: String, isStreaming: Bool = false) {
            self.question = question
            self.text = text
            self.isStreaming = isStreaming
        }
    }

    private(set) var current: Answer?
    private(set) var copied = false
    var isVisible: Bool { current != nil }

    @ObservationIgnored var onCopiedFallback: (() -> Void)?
    @ObservationIgnored var onUserClose: (() -> Void)?
    @ObservationIgnored private let inserter: Inserter
    @ObservationIgnored private var copiedResetTask: Task<Void, Never>?

    init(inserter: Inserter) { self.inserter = inserter }

    func showStreaming(question: String, text: String) {
        let next = Answer(question: question, text: text, isStreaming: true)
        guard current != next else { return }
        if current == nil || current?.question != question {
            copiedResetTask?.cancel()
            copied = false
        }
        current = next
    }

    func show(question: String, answer: String) {
        copiedResetTask?.cancel()
        copied = false
        current = Answer(question: question, text: answer, isStreaming: false)
    }

    func close() {
        let wasStreaming = current?.isStreaming == true
        dismiss()
        if wasStreaming { onUserClose?() }
    }

    func dismiss() {
        copiedResetTask?.cancel()
        copied = false
        current = nil
    }

    func copy() {
        guard let current, !current.isStreaming else { return }
        inserter.copy(current.text)
        copied = true
        copiedResetTask?.cancel()
        copiedResetTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1_500))
            guard let self, !Task.isCancelled else { return }
            self.copied = false
        }
    }

    @discardableResult
    func insert() -> Inserter.Result? {
        guard let current, !current.isStreaming else { return nil }
        let result = inserter.paste(current.text)
        dismiss()
        if result == .copied { onCopiedFallback?() }
        return result
    }
}
