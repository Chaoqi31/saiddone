import AppKit
import AVFoundation
import Foundation
import os
import SaidDoneCore
import Testing
@testable import SaidDoneApp
@testable import SaidDoneEngines

@MainActor
struct StreamingDictationTests {
    private struct Harness {
        let dictation: Dictation
        let history: HistoryStore
        let recorder: Recorder
        let backend: MockRecorderBackend
        let transcriber: MockStreamingTranscriber
        let engines: Engines
        let pasteboard: NSPasteboard
        let setup: EngineSetup
    }

    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "SaidDoneStreamAppTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeHarness(
        folder: URL,
        transcriber: MockStreamingTranscriber,
        warm: Bool = true,
        screenContext: ScreenContextMode = .off,
        contextProbe: @escaping Dictation.ContextCapture = { _, _, _, _ in .empty },
        chatDelay: Duration = .zero
    ) async throws -> Harness {
        let server = MockChatServer(delay: chatDelay)
        let endpoint = CloudEndpoint(vendor: "openai", baseURL: server.baseURL, model: "polish-model")

        let settings = SettingsStore(url: folder.appending(path: "settings.json"))
        settings.prefs.speech = .cloud(endpoint)
        settings.prefs.ai = .cloud(endpoint)
        settings.prefs.spokenLanguage = .fixed(.chinese)
        settings.prefs.sounds = false
        settings.prefs.muteWhileRecording = false
        settings.prefs.learnFromCorrections = false
        settings.prefs.screenContext = screenContext
        settings.prefs.shareContextWithCloud = true

        let vault = Vault(item: nil)
        vault.setKey("sk-stream-test", for: "openai")
        let permissions = PermissionsModel(probe: .fixed(microphone: .authorized, accessibility: true))
        let library = ModelLibrary(files: ModelFiles(root: folder))
        let setupStatus = SetupStatus(settings: settings, vault: vault, library: library, permissions: permissions)
        let history = HistoryStore(folder: folder.appending(path: "history"))
        let dictionary = DictionaryStore(url: folder.appending(path: "dictionary.json"))
        let pasteboard = NSPasteboard(name: .init("StreamDictation-\(UUID().uuidString)"))
        let inserter = Inserter(pasteboard: pasteboard, isTrusted: { false })
        let answers = AnswerPanel(inserter: inserter)
        let backend = MockRecorderBackend()
        let recorder = Recorder(backend: backend, isAuthorized: { true }, observeDevices: false)
        let engines = Engines(
            files: ModelFiles(root: folder),
            makeSession: { _ in server.session },
            idleTimeout: nil,
            makeTranscriber: { _, _ in transcriber }
        )
        let engineSetup = EngineSetup(settings.prefs, key: vault.key)
        if warm {
            _ = try await engines.preparedPipeline(for: engineSetup, runtimeProxy: settings.prefs.proxy)
        }
        let dictation = Dictation(
            settings: settings,
            vault: vault,
            dictionary: dictionary,
            history: history,
            engines: engines,
            recorder: recorder,
            inserter: inserter,
            answers: answers,
            setup: setupStatus,
            contextProbe: contextProbe
        )
        return Harness(
            dictation: dictation,
            history: history,
            recorder: recorder,
            backend: backend,
            transcriber: transcriber,
            engines: engines,
            pasteboard: pasteboard,
            setup: engineSetup
        )
    }

    private func appendSpeechChunks(to capture: Capture, seconds: Double, chunkFrames: Int = 1_600, amplitude: Float = 0.35) {
        let total = Int(seconds * 16_000)
        var offset = 0
        while offset < total {
            let count = min(chunkFrames, total - offset)
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
            buffer.frameLength = AVAudioFrameCount(count)
            if let ptr = buffer.floatChannelData?[0] {
                for i in 0..<count {
                    ptr[i] = Float(sin(Double(offset + i) * 0.05)) * amplitude
                }
            }
            capture.append(buffer)
            offset += count
        }
    }

    private func waitUntil(timeoutMs: Int = 2_000, _ condition: () async -> Bool) async {
        let steps = max(1, timeoutMs / 5)
        for _ in 0..<steps {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func chunksStreamLiveDuringRecordingAndHistoryKeepsFullAudio() async throws {
        let transcriber = MockStreamingTranscriber(transcripts: ["流式识别结果"])
        let harness = try await makeHarness(folder: try temporaryFolder(), transcriber: transcriber)

        harness.dictation.start(.dictation)
        await waitUntil { harness.backend.pendingCount == 1 }
        let startCall = try #require(harness.backend.resolveNext(with: .started))
        await waitUntil { harness.recorder.state == .recording }

        appendSpeechChunks(to: startCall.capture, seconds: 0.4)
        appendSpeechChunks(to: startCall.capture, seconds: 0.4)

        await waitUntil {
            guard let session = transcriber.sessions.first else { return false }
            return await session.totalFedSamples >= 12_800
        }
        let liveSession = try #require(transcriber.sessions.first)
        let fedBeforeStop = await liveSession.totalFedSamples
        #expect(fedBeforeStop == 12_800, "chunks must stream live before stop (got \(fedBeforeStop))")
        #expect(await liveSession.finishCount == 0)

        harness.dictation.finish()
        await waitUntil { harness.dictation.phase == .idle }

        #expect(await liveSession.finishCount == 1)
        #expect(await liveSession.cancelCount == 0)
        #expect(transcriber.batchCallCount == 0, "streaming path must not call batch transcribe")

        let entries = await harness.history.page(HistoryQuery())
        let entry = try #require(entries.first)
        #expect(entry.transcript == "流式识别结果")
        let reopened = try #require(await harness.history.reopen(entry.id))
        #expect(reopened.entry.hasAudio)
        #expect(reopened.audio.duration > 0.7)
    }

    @Test func fastContextEntitiesMergeIntoLiveSessionHints() async throws {
        let transcriber = MockStreamingTranscriber(transcripts: ["WhisperKit 很稳"])
        let harness = try await makeHarness(
            folder: try temporaryFolder(),
            transcriber: transcriber,
            screenContext: .window,
            contextProbe: { _, _, _, _ in
                ActiveContext(appName: "Xcode", entities: ["WhisperKit", "ClauseVAD"])
            }
        )

        harness.dictation.start(.dictation)
        await waitUntil { harness.backend.pendingCount == 1 }
        let startCall = try #require(harness.backend.resolveNext(with: .started))
        await waitUntil { harness.recorder.state == .recording }
        appendSpeechChunks(to: startCall.capture, seconds: 0.4)
        await waitUntil { !transcriber.sessions.isEmpty }
        harness.dictation.finish()
        await waitUntil { harness.dictation.phase == .idle }

        let session = try #require(transcriber.sessions.first)
        #expect(session.hints.vocabulary.contains("WhisperKit"))
        #expect(session.hints.vocabulary.contains("ClauseVAD"))
    }

    @Test func escapeDuringRecordingCancelsLiveSessionWithZeroLeaks() async throws {
        let transcriber = MockStreamingTranscriber(transcripts: ["should not finish"])
        let harness = try await makeHarness(folder: try temporaryFolder(), transcriber: transcriber)

        harness.dictation.start(.dictation)
        await waitUntil { harness.backend.pendingCount == 1 }
        let startCall = try #require(harness.backend.resolveNext(with: .started))
        await waitUntil { harness.recorder.state == .recording }
        appendSpeechChunks(to: startCall.capture, seconds: 0.4)

        await waitUntil {
            guard let s = transcriber.sessions.first else { return false }
            return await s.totalFedSamples > 0
        }

        harness.dictation.cancel()
        let session = try #require(transcriber.sessions.first)
        await waitUntil { await session.cancelCount >= 1 && harness.dictation.phase == .idle }

        #expect(await session.cancelCount >= 1)
        #expect(await session.finishCount == 0)
        #expect(await harness.history.page(HistoryQuery()).isEmpty)
    }

    @Test func rapidBackToBackRecordingsIsolateLiveSessionsCleanly() async throws {
        let transcriber = MockStreamingTranscriber(transcripts: ["第一段话", "第二段话"])
        let harness = try await makeHarness(
            folder: try temporaryFolder(),
            transcriber: transcriber,
            chatDelay: .milliseconds(80)
        )

        harness.dictation.start(.dictation)
        await waitUntil { harness.backend.pendingCount == 1 }
        let call1 = try #require(harness.backend.resolveNext(with: .started))
        await waitUntil { harness.recorder.state == .recording }
        appendSpeechChunks(to: call1.capture, seconds: 0.5)
        harness.dictation.finish()

        harness.dictation.start(.dictation)
        await waitUntil { harness.backend.pendingCount == 1 }
        let call2 = try #require(harness.backend.resolveNext(with: .started))
        await waitUntil { harness.recorder.state == .recording }
        appendSpeechChunks(to: call2.capture, seconds: 0.9)
        harness.dictation.finish()

        await waitUntil(timeoutMs: 3_000) {
            guard harness.dictation.phase == .idle else { return false }
            return (await harness.history.page(HistoryQuery())).count == 2
        }

        let sessions = transcriber.sessions
        #expect(sessions.count == 2, "each recording must get its own isolated live session")
        #expect(ObjectIdentifier(sessions[0]) != ObjectIdentifier(sessions[1]))
        let fed0 = await sessions[0].totalFedSamples
        let fed1 = await sessions[1].totalFedSamples
        #expect(fed0 == 8_000, "session 0 got \(fed0), session 1 got \(fed1)")
        #expect(fed1 == 14_400, "session 1 got \(fed1), session 0 got \(fed0)")
        #expect(await sessions[0].finishCount == 1)
        #expect(await sessions[1].finishCount == 1)
        #expect(transcriber.batchCallCount == 0)

        let entries = await harness.history.page(HistoryQuery())
        let transcripts = Set(entries.compactMap(\.transcript))
        #expect(transcripts == ["第一段话", "第二段话"])
    }

    @Test func coldStartAndSessionStartFailureFallBackToBatchCleanly() async throws {
        let coldTranscriber = MockStreamingTranscriber(transcripts: ["unused"], batchText: "冷启动批量结果")
        let coldHarness = try await makeHarness(folder: try temporaryFolder(), transcriber: coldTranscriber, warm: false)
        coldHarness.dictation.start(.dictation)
        await waitUntil { coldHarness.backend.pendingCount == 1 }
        let call1 = try #require(coldHarness.backend.resolveNext(with: .started))
        await waitUntil { coldHarness.recorder.state == .recording }
        appendSpeechChunks(to: call1.capture, seconds: 0.4)
        coldHarness.dictation.finish()
        await waitUntil { coldHarness.dictation.phase == .idle }
        #expect(coldTranscriber.batchCallCount == 1)
        #expect(coldTranscriber.sessions.isEmpty)

        let failTranscriber = MockStreamingTranscriber(
            transcripts: [],
            batchText: "建连失败批量回退",
            failStartSession: true
        )
        let failHarness = try await makeHarness(folder: try temporaryFolder(), transcriber: failTranscriber, warm: true)
        failHarness.dictation.start(.dictation)
        await waitUntil { failHarness.backend.pendingCount == 1 }
        let call2 = try #require(failHarness.backend.resolveNext(with: .started))
        await waitUntil { failHarness.recorder.state == .recording }
        appendSpeechChunks(to: call2.capture, seconds: 0.4)
        failHarness.dictation.finish()
        await waitUntil { failHarness.dictation.phase == .idle }
        #expect(failTranscriber.batchCallCount == 1)
        let entries = await failHarness.history.page(HistoryQuery())
        #expect(entries.first?.transcript == "建连失败批量回退")
    }
}

private actor MockLiveSession: TranscriptionSession {
    let hints: RecognitionHints
    let transcript: String
    private(set) var totalFedSamples = 0
    private(set) var finishCount = 0
    private(set) var cancelCount = 0

    init(hints: RecognitionHints, transcript: String) {
        self.hints = hints
        self.transcript = transcript
    }

    func feed(_ samples: [Float]) async {
        totalFedSamples += samples.count
    }

    func finish() async throws(EngineError) -> String {
        finishCount += 1
        return transcript
    }

    func cancel() async {
        cancelCount += 1
    }
}

private final class MockStreamingTranscriber: StreamingTranscriber {
    private struct State {
        var remainingTranscripts: [String]
        var sessions: [MockLiveSession] = []
        var batchCalls = 0
    }

    private let state: OSAllocatedUnfairLock<State>
    private let batchText: String
    private let failStartSession: Bool

    init(transcripts: [String], batchText: String = "batch", failStartSession: Bool = false) {
        self.state = OSAllocatedUnfairLock(initialState: State(remainingTranscripts: transcripts))
        self.batchText = batchText
        self.failStartSession = failStartSession
    }

    var sessions: [MockLiveSession] { state.withLock(\.sessions) }
    var batchCallCount: Int { state.withLock(\.batchCalls) }

    func startSession(hints: RecognitionHints) async throws(EngineError) -> any TranscriptionSession {
        if failStartSession { throw .offline }
        let session: MockLiveSession = state.withLock { s in
            let text = s.remainingTranscripts.isEmpty ? "live" : s.remainingTranscripts.removeFirst()
            let created = MockLiveSession(hints: hints, transcript: text)
            s.sessions.append(created)
            return created
        }
        return session
    }

    func transcribe(_ audio: AudioSamples, hints: RecognitionHints) async throws(EngineError) -> String {
        state.withLock { $0.batchCalls += 1 }
        return batchText
    }
}

private final class MockRecorderBackend: RecorderBackend {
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
            state.withLock { $0.append(StartCall(generation: generation, capture: capture, continuation: continuation)) }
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

private final class MockChatServer: Sendable {
    let host = "\(UUID().uuidString.lowercased()).streamapp.test"
    var baseURL: URL { URL(string: "https://\(host)/v1")! }
    let session: URLSession
    let delay: Duration

    init(delay: Duration = .zero) {
        self.delay = delay
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockChatProtocol.self]
        self.session = URLSession(configuration: config)
        MockChatProtocol.register(self)
    }
}

private final class MockChatProtocol: URLProtocol, @unchecked Sendable {
    private static let servers = OSAllocatedUnfairLock<[String: MockChatServer]>(initialState: [:])

    static func register(_ server: MockChatServer) {
        servers.withLock { $0[server.host] = server }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let server = Self.servers.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let bodyData: Data
        if let direct = request.httpBody {
            bodyData = direct
        } else if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buf = [UInt8](repeating: 0, count: 16_384)
            var out = Data()
            while stream.hasBytesAvailable {
                let n = stream.read(&buf, maxLength: buf.count)
                if n <= 0 { break }
                out.append(buf, count: n)
            }
            bodyData = out
        } else {
            bodyData = Data()
        }

        let delayNs = UInt64(server.delay.components.seconds) * 1_000_000_000
            + UInt64(max(0, server.delay.components.attoseconds) / 1_000_000_000)

        let finish: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            var reply = "ok"
            if let json = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any],
               let messages = json["messages"] as? [[String: Any]],
               let userText = messages.last?["content"] as? String,
               let start = userText.range(of: "<transcription>"),
               let end = userText.range(of: "</transcription>") {
                reply = String(userText[start.upperBound..<end.lowerBound])
            }
            let payload = try! JSONSerialization.data(withJSONObject: [
                "choices": [["message": ["content": reply]]],
            ])
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: payload)
            self.client?.urlProtocolDidFinishLoading(self)
        }

        if delayNs > 0 {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .nanoseconds(Int(delayNs)), execute: finish)
        } else {
            finish()
        }
    }
}
