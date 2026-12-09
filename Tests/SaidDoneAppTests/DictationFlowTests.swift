import AppKit
import AVFoundation
import Foundation
import os
import SaidDoneCore
import Testing
@testable import SaidDoneApp
@testable import SaidDoneEngines

@MainActor
struct DictationFlowTests {
    private struct Harness {
        let dictation: Dictation
        let history: HistoryStore
        let dictionary: DictionaryStore
        let answers: AnswerPanel
        let settings: SettingsStore
    }

    private func makeHarness(
        folder: URL,
        probe: PermissionsModel.Probe = .fixed(microphone: .denied, accessibility: true),
        inserter: Inserter? = nil,
        recorder: Recorder? = nil
    ) -> Harness {
        let settings = SettingsStore(url: folder.appending(path: "settings.json"))
        let permissions = PermissionsModel(probe: probe)
        let library = ModelLibrary(files: ModelFiles(root: folder))
        let setup = SetupStatus(settings: settings, vault: Vault(item: nil), library: library, permissions: permissions)
        let history = HistoryStore(folder: folder.appending(path: "history"))
        let dictionary = DictionaryStore(url: folder.appending(path: "dictionary.json"))
        let resolvedInserter = inserter ?? Inserter(
            pasteboard: NSPasteboard(name: .init("DictationFlowTests-\(UUID().uuidString)")),
            isTrusted: { false }
        )
        let answers = AnswerPanel(inserter: resolvedInserter)
        let dictation = Dictation(
            settings: settings,
            vault: Vault(item: nil),
            dictionary: dictionary,
            history: history,
            engines: Engines(files: ModelFiles(root: folder)),
            recorder: recorder ?? Recorder(),
            inserter: resolvedInserter,
            answers: answers,
            setup: setup
        )
        return Harness(dictation: dictation, history: history, dictionary: dictionary, answers: answers, settings: settings)
    }

    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "SaidDoneFlowTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func aShortcutWithoutMicrophonePermissionShowsSetupNeededAndRecordsNothing() async throws {
        let folder = try temporaryFolder()
        let harness = makeHarness(folder: folder, probe: .fixed(microphone: .denied, accessibility: true))
        let dictation = harness.dictation

        let (gestures, feed) = AsyncStream.makeStream(of: Gesture.self)
        async let consumed: Void = dictation.run(gestures)
        let gesture = GestureID(raw: 1)
        feed.yield(.pressed(.dictation, gesture))
        feed.yield(.released(.dictation, gesture, held: .seconds(1)))
        await settled()

        #expect(dictation.notice == .setupNeeded(.microphoneNotAllowed))
        #expect(dictation.phase == .idle)
        #expect(await harness.history.page(HistoryQuery()).isEmpty, "a blocked recording never becomes history")
        feed.finish()
        _ = await consumed
    }

    @Test func aShortcutWithoutAccessibilityShowsAccessibilitySetupNeeded() async throws {
        let folder = try temporaryFolder()
        let harness = makeHarness(folder: folder, probe: .fixed(microphone: .authorized, accessibility: false))
        let dictation = harness.dictation

        let (gestures, feed) = AsyncStream.makeStream(of: Gesture.self)
        async let consumed: Void = dictation.run(gestures)
        let gesture = GestureID(raw: 1)
        feed.yield(.pressed(.dictation, gesture))
        feed.yield(.released(.dictation, gesture, held: .seconds(1)))
        await settled()

        #expect(dictation.notice == .setupNeeded(.accessibilityNotAllowed))
        #expect(dictation.phase == .idle)
        feed.finish()
        _ = await consumed
    }

    @Test func escapeBetweenRecordingsOnlyClosesTheAnswerPanel() async throws {
        let folder = try temporaryFolder()
        let harness = makeHarness(folder: folder)
        let dictation = harness.dictation
        harness.answers.show(question: "q", answer: "a")
        let (gestures, feed) = AsyncStream.makeStream(of: Gesture.self)
        async let consumed: Void = dictation.run(gestures)
        feed.yield(.escape)
        await settled()
        #expect(!harness.answers.isVisible)
        #expect(dictation.notice == nil)
        #expect(dictation.phase == .idle)
        feed.finish()
        _ = await consumed
    }

    @Test func retryingAnUnknownEntrySaysSo() async throws {
        let folder = try temporaryFolder()
        let harness = makeHarness(folder: folder)
        harness.dictation.retry(UUID())
        await settled()
        #expect(harness.dictation.notice == .retryUnavailable)
    }

    @Test func answerPanelInsertFallbackSurfacesCopiedNotice() async throws {
        let folder = try temporaryFolder()
        let pasteboard = NSPasteboard(name: .init("AnswerFallback-\(UUID().uuidString)"))
        let inserter = Inserter(pasteboard: pasteboard, isTrusted: { true }, hasEditableTarget: { false })
        let harness = makeHarness(folder: folder, inserter: inserter)
        harness.answers.show(question: "q", answer: "Fallback answer")
        let result = harness.answers.insert()
        #expect(result == .copied)
        #expect(!harness.answers.isVisible)
        #expect(pasteboard.string(forType: .string) == "Fallback answer")
        #expect(harness.dictation.notice == .copied)
    }

    @Test func undoLastLearnedRevertsAddedTermsAndDismissesNotice() async throws {
        let folder = try temporaryFolder()
        let harness = makeHarness(folder: folder)
        harness.dictation.learn([Correction(heard: "Verso", meant: "Vercel")])
        #expect(harness.dictionary.lexicon.terms.map(\.text) == ["Vercel"])
        #expect(harness.dictation.notice == .learned(["Vercel"]))

        harness.dictation.undoLastLearned()
        #expect(harness.dictionary.lexicon.terms.isEmpty)
        #expect(harness.dictation.notice == nil)
    }

    @Test func aiBudgetPassesRequestThroughForAskAndDictationModes() {
        let cloudSetup = EngineSetup(
            speech: SpeechSetup(.whisper(.largeV3Turbo), key: "", proxy: nil),
            ai: AISetup(.cloud(CloudPreset.deepseek.defaultEndpoint), key: "sk-test", proxy: nil)
        )
        let localSetup = EngineSetup(
            speech: SpeechSetup(.whisper(.largeV3Turbo), key: "", proxy: nil),
            ai: AISetup(.qwen(.qwen3_4B), key: "", proxy: nil)
        )

        #expect(Dictation.aiBudget(for: cloudSetup, audio: .seconds(2), request: .ask(selection: "")) == .seconds(30))
        #expect(Dictation.aiBudget(for: localSetup, audio: .seconds(2), request: .ask(selection: "hi")) == .seconds(60))
        #expect(Dictation.aiBudget(for: cloudSetup, audio: .seconds(2), request: .dictate) == .seconds(8))
        #expect(Dictation.aiBudget(for: localSetup, audio: .seconds(2), request: .dictate) == .seconds(30))
        #expect(Dictation.aiBudget(for: cloudSetup, audio: .seconds(60), request: .translate(to: .english)) == .seconds(24))
    }

    @Test func boundedShutdownCompletesWithoutDeadlockingMainActorAndEnforcesTimeout() {
        let completed = AppRoot.runBoundedShutdown(timeout: .milliseconds(500)) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(completed)

        let clock = ContinuousClock()
        let start = clock.now
        let timedOut = AppRoot.runBoundedShutdown(timeout: .milliseconds(30)) {
            try? await Task.sleep(for: .seconds(5))
        }
        let elapsed = start.duration(to: clock.now)
        #expect(!timedOut)
        #expect(elapsed < .seconds(1))
    }

    @Test func answerPanelStreamingLifecycleGuardsCopyInsertUntilFinished() {
        let pasteboard = NSPasteboard(name: .init("AnswerStreaming-\(UUID().uuidString)"))
        pasteboard.clearContents()
        let inserter = Inserter(pasteboard: pasteboard, isTrusted: { false })
        let panel = AnswerPanel(inserter: inserter)

        panel.showStreaming(question: "what is Swift?", text: "Swift ")
        #expect(panel.isVisible)
        #expect(panel.current == AnswerPanel.Answer(question: "what is Swift?", text: "Swift ", isStreaming: true))
        panel.copy()
        #expect(!panel.copied)
        #expect(panel.insert() == nil)
        #expect(pasteboard.string(forType: .string) == nil)
        #expect(panel.isVisible)

        panel.showStreaming(question: "what is Swift?", text: "Swift is fast.")
        #expect(panel.current?.text == "Swift is fast.")
        #expect(panel.current?.isStreaming == true)

        panel.show(question: "what is Swift?", answer: "Swift is fast.")
        #expect(panel.current?.isStreaming == false)
        panel.copy()
        #expect(panel.copied)
        #expect(pasteboard.string(forType: .string) == "Swift is fast.")
    }

    @Test func dictationStreamsPartialAskAnswerToAnswerPanelAndTransitionsToFinal() async throws {
        let folder = try temporaryFolder()
        let gate = DispatchSemaphore(value: 0)
        let firstChunkSent = OSAllocatedUnfairLock(initialState: false)
        let server = GatedStreamingStubServer(
            transcript: "what is Swift?",
            streamChunks: [
                "data: {\"choices\":[{\"delta\":{\"content\":\"ANS\"}}]}\n\n",
                "data: {\"choices\":[{\"delta\":{\"content\":\"WER:\\n\"}}]}\n\n",
                "data: {\"choices\":[{\"delta\":{\"content\":\"Swift \"}}]}\n\n",
            ],
            tailChunks: [
                "data: {\"choices\":[{\"delta\":{\"content\":\"is fast.\"}}]}\n\n",
                "data: [DONE]\n\n",
            ],
            onFirstBatchSent: { firstChunkSent.withLock { $0 = true } },
            releaseTail: gate
        )
        let harness = makeStreamingAskHarness(folder: folder, server: server)

        harness.dictation.start(.ask)
        await waitUntil { harness.backend.pendingCount == 1 }
        let startCall = try #require(harness.backend.resolveNext(with: .started))
        await waitUntil { harness.recorder.state == .recording }
        appendSpeech(to: startCall.capture)
        harness.dictation.finish()

        // Mid-stream: AnswerPanel opens with stripped body and isStreaming == true before tail chunks release.
        await waitUntil(timeoutMs: 2_000) {
            firstChunkSent.withLock { $0 } && harness.answers.current?.text == "Swift "
        }
        #expect(harness.answers.isVisible)
        #expect(harness.answers.current == AnswerPanel.Answer(question: "what is Swift?", text: "Swift ", isStreaming: true))

        // Release remaining SSE chunks and confirm clean transition to final non-streaming answer.
        gate.signal()
        await waitUntil(timeoutMs: 2_000) {
            harness.answers.current?.isStreaming == false && harness.dictation.phase == .idle
        }
        #expect(harness.answers.current == AnswerPanel.Answer(question: "what is Swift?", text: "Swift is fast.", isStreaming: false))
        let entries = await harness.history.page(HistoryQuery())
        #expect(entries.first?.outcome == .delivered("Swift is fast.", .answered))
    }

    @Test func cancellingAskMidStreamClosesAnswerPanelCleanly() async throws {
        let folder = try temporaryFolder()
        let gate = DispatchSemaphore(value: 0)
        let firstChunkSent = OSAllocatedUnfairLock(initialState: false)
        let server = GatedStreamingStubServer(
            transcript: "explain actors",
            streamChunks: [
                "data: {\"choices\":[{\"delta\":{\"content\":\"ANSWER:\\nPartial \"}}]}\n\n",
                "data: {\"choices\":[{\"delta\":{\"content\":\"answer\"}}]}\n\n",
            ],
            tailChunks: [
                "data: {\"choices\":[{\"delta\":{\"content\":\" after cancel\"}}]}\n\n",
                "data: [DONE]\n\n",
            ],
            onFirstBatchSent: { firstChunkSent.withLock { $0 = true } },
            releaseTail: gate
        )
        let harness = makeStreamingAskHarness(folder: folder, server: server)

        harness.dictation.start(.ask)
        await waitUntil { harness.backend.pendingCount == 1 }
        let startCall = try #require(harness.backend.resolveNext(with: .started))
        await waitUntil { harness.recorder.state == .recording }
        appendSpeech(to: startCall.capture)
        harness.dictation.finish()

        await waitUntil(timeoutMs: 2_000) {
            firstChunkSent.withLock { $0 } && harness.answers.current?.text == "Partial answer"
        }
        #expect(harness.answers.current?.isStreaming == true)

        harness.dictation.cancel()
        gate.signal()
        await waitUntil(timeoutMs: 2_000) { harness.dictation.phase == .idle }
        await settled()
        #expect(!harness.answers.isVisible, "cancelled streaming Ask must close AnswerPanel and keep it closed")
        #expect(harness.answers.current == nil)
    }

    private struct StreamingAskHarness {
        let dictation: Dictation
        let history: HistoryStore
        let answers: AnswerPanel
        let recorder: Recorder
        let backend: StreamingStubRecorderBackend
    }

    private func makeStreamingAskHarness(folder: URL, server: GatedStreamingStubServer) -> StreamingAskHarness {
        let endpoint = CloudEndpoint(vendor: "openai", baseURL: server.baseURL, model: "stream-model")
        let settings = SettingsStore(url: folder.appending(path: "settings.json"))
        settings.prefs.speech = .cloud(endpoint)
        settings.prefs.ai = .cloud(endpoint)
        settings.prefs.sounds = false
        settings.prefs.muteWhileRecording = false
        settings.prefs.screenContext = .off

        let vault = Vault(item: nil)
        vault.setKey("sk-stream", for: "openai")
        let permissions = PermissionsModel(probe: .fixed(microphone: .authorized, accessibility: true))
        let library = ModelLibrary(files: ModelFiles(root: folder))
        let setup = SetupStatus(settings: settings, vault: vault, library: library, permissions: permissions)
        let history = HistoryStore(folder: folder.appending(path: "history"))
        let dictionary = DictionaryStore(url: folder.appending(path: "dictionary.json"))
        let pasteboard = NSPasteboard(name: .init("StreamingAsk-\(UUID().uuidString)"))
        let inserter = Inserter(
            pasteboard: pasteboard,
            isTrusted: { false },
            readSelection: { Inserter.SelectionProbe(rangeLength: nil, text: nil) },
            sendCopy: {}
        )
        let answers = AnswerPanel(inserter: inserter)
        let backend = StreamingStubRecorderBackend()
        let recorder = Recorder(backend: backend, isAuthorized: { true }, observeDevices: false)
        let engines = Engines(files: ModelFiles(root: folder), makeSession: { _ in server.session }, idleTimeout: nil)
        let dictation = Dictation(
            settings: settings,
            vault: vault,
            dictionary: dictionary,
            history: history,
            engines: engines,
            recorder: recorder,
            inserter: inserter,
            answers: answers,
            setup: setup
        )
        return StreamingAskHarness(dictation: dictation, history: history, answers: answers,
                                   recorder: recorder, backend: backend)
    }

    private func appendSpeech(to capture: Capture) {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000)!
        buffer.frameLength = 16_000
        if let ptr = buffer.floatChannelData?[0] {
            for i in 0..<16_000 { ptr[i] = Float(sin(Double(i) * 0.05) * 0.4) }
        }
        capture.append(buffer)
    }

    private func waitUntil(timeoutMs: Int = 1_000, _ condition: () -> Bool) async {
        let steps = max(1, timeoutMs / 5)
        for _ in 0..<steps {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Effects run inside `raise`, and jobs hop actors; give the main actor a moment to drain both.
    private func settled() async {
        for _ in 0..<20 {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

extension DictationFlowTests {
    /// Retry runs the saved audio through the real pipeline again. No model is installed in the test folder, so
    /// the rerun fails with modelMissing and the entry closes as failed again — no microphone involved.
    @Test func retryingASavedEntryRerunsItAndClosesWithAFailure() async throws {
        let folder = try temporaryFolder()
        let harness = makeHarness(folder: folder)
        let job = entry()
        await harness.history.open(job, audio: speech())
        await harness.history.close(job.id, transcript: nil, outcome: .failed(.offline), retention: .forever)

        harness.dictation.retry(job.id)
        await settled()

        let row = await harness.history.entry(job.id)
        #expect(row?.outcome == .failed(.modelMissing))
        #expect(harness.dictation.phase == .idle)
    }

    private func entry() -> HistoryEntry {
        HistoryEntry(id: UUID(), created: .now, request: .dictate, app: "com.apple.TextEdit", audioSeconds: 1,
                     hasAudio: true)
    }

    private func speech() -> AudioSamples { AudioSamples(samples: [Float](repeating: 0.1, count: 16_000)) }
}

private final class StreamingStubRecorderBackend: RecorderBackend, @unchecked Sendable {
    struct StartCall: Sendable {
        let generation: Int
        let capture: Capture
        let continuation: CheckedContinuation<BackendStartOutcome, Never>
    }

    private let state = OSAllocatedUnfairLock(initialState: [StartCall]())

    var pendingCount: Int { state.withLock(\.count) }

    func cancelUpTo(_ generation: Int) {}
    func stop(generation: Int) {}

    func start(generation: Int, device: String?, bluetooth: Bool, keep: Bool, capture: Capture,
               onCaptureLost: @escaping @Sendable (Int) -> Void) async -> BackendStartOutcome {
        await withCheckedContinuation { continuation in
            state.withLock {
                $0.append(StartCall(generation: generation, capture: capture, continuation: continuation))
            }
        }
    }

    @discardableResult
    func resolveNext(with outcome: BackendStartOutcome) -> StartCall? {
        let call = state.withLock { calls -> StartCall? in
            guard !calls.isEmpty else { return nil }
            return calls.removeFirst()
        }
        call?.continuation.resume(returning: outcome)
        return call
    }
}

private final class GatedStreamingStubServer: @unchecked Sendable {
    let host = "\(UUID().uuidString.lowercased()).streamtest"
    var baseURL: URL { URL(string: "https://\(host)/v1")! }
    let session: URLSession
    let transcript: String
    let streamChunks: [Data]
    let tailChunks: [Data]
    let onFirstBatchSent: @Sendable () -> Void
    let releaseTail: DispatchSemaphore

    init(transcript: String, streamChunks: [String], tailChunks: [String],
         onFirstBatchSent: @escaping @Sendable () -> Void, releaseTail: DispatchSemaphore) {
        self.transcript = transcript
        self.streamChunks = streamChunks.map { Data($0.utf8) }
        self.tailChunks = tailChunks.map { Data($0.utf8) }
        self.onFirstBatchSent = onFirstBatchSent
        self.releaseTail = releaseTail
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GatedStreamingProtocol.self]
        self.session = URLSession(configuration: configuration)
        GatedStreamingProtocol.register(self)
    }
}

private final class GatedStreamingProtocol: URLProtocol, @unchecked Sendable {
    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var servers: [String: GatedStreamingStubServer] = [:]

    private let stateLock = NSLock()
    private var stopped = false

    static func register(_ server: GatedStreamingStubServer) {
        registryLock.withLock { servers[server.host] = server }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { stateLock.withLock { stopped = true } }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let server = Self.registryLock.withLock({ Self.servers[host] })
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let path = url.path
        if path.hasSuffix("/audio/transcriptions") {
            let body = try! JSONSerialization.data(withJSONObject: ["text": server.transcript])
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if path.hasSuffix("/chat/completions") {
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "text/event-stream"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let proto = self
            DispatchQueue.global(qos: .userInitiated).async {
                for chunk in server.streamChunks {
                    if proto.stateLock.withLock({ proto.stopped }) { return }
                    proto.client?.urlProtocol(proto, didLoad: chunk)
                }
                server.onFirstBatchSent()
                _ = server.releaseTail.wait(timeout: .now() + .seconds(5))
                for chunk in server.tailChunks {
                    if proto.stateLock.withLock({ proto.stopped }) { return }
                    proto.client?.urlProtocol(proto, didLoad: chunk)
                }
                if proto.stateLock.withLock({ proto.stopped }) { return }
                proto.client?.urlProtocolDidFinishLoading(proto)
            }
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{\"data\":[]}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
