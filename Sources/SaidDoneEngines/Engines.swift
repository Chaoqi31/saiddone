import CryptoKit
import Foundation
import os
import SaidDoneCore

/// An engine with weights to load before its first use.
protocol LocalEngine: Sendable {
    func load() async throws(EngineError)
}

/// Everything that decides which transcriber to build. On-device engines ignore the key and the proxy, so editing
/// either never reloads a model.
public struct SpeechSetup: Hashable, Sendable {
    public let engine: SpeechEngine
    public let key: String
    public let proxy: Proxy?

    public init(_ engine: SpeechEngine, key: String, proxy: Proxy?) {
        let local = engine.localModel != nil
        self.engine = engine
        self.key = local ? "" : key
        self.proxy = local ? nil : proxy
    }
}

/// Everything that decides which chat model to build.
public struct AISetup: Hashable, Sendable {
    public let engine: AIEngine
    public let key: String
    public let proxy: Proxy?

    public init(_ engine: AIEngine, key: String, proxy: Proxy?) {
        self.engine = engine
        self.key = engine.isLocal ? "" : key
        self.proxy = engine.isLocal ? nil : proxy
    }
}

/// Web search for Ask answers. Empty key = not set up, and the pipeline runs without it.
public struct SearchSetup: Hashable, Sendable {
    public let key: String
    public let proxy: Proxy?
    /// A different endpoint for tests and self-hosting; nil = Tavily itself.
    public let endpoint: URL?

    public init(key: String, proxy: Proxy?, endpoint: URL? = nil) {
        self.key = key
        self.proxy = proxy
        self.endpoint = endpoint
    }
}

public struct EngineSetup: Hashable, Sendable {
    public var speech: SpeechSetup
    public var ai: AISetup
    public var search: SearchSetup?

    public init(speech: SpeechSetup, ai: AISetup, search: SearchSetup? = nil) {
        self.speech = speech
        self.ai = ai
        self.search = search
    }

    /// `key` returns the stored credential for a vendor, "" when there is none.
    public init(_ prefs: Preferences, key: (VendorID) -> String) {
        speech = SpeechSetup(prefs.speech, key: prefs.speech.vendor.map(key) ?? "", proxy: prefs.proxy)
        ai = AISetup(prefs.ai, key: prefs.ai.vendor.map(key) ?? "", proxy: prefs.proxy)
        let tavily = key(.tavily)
        if !tavily.isEmpty { search = SearchSetup(key: tavily, proxy: prefs.proxy) }
    }
}

private final class MemoryPressureMonitor: @unchecked Sendable {
    private let source: DispatchSourceMemoryPressure

    init() {
        self.source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical],
                                                              queue: .global(qos: .utility))
    }

    func start(handler: @escaping @Sendable () -> Void) {
        source.setEventHandler(handler: handler)
        source.resume()
    }

    deinit {
        source.cancel()
    }
}

/// The only place engines are built. Keeps one warm instance per half, so switching the AI model keeps the loaded
/// speech model, and the same setup always gets the same instances.
public actor Engines {
    public static let defaultIdleTimeout: Duration = .seconds(20 * 60)

    private struct PrimeKey: Hashable {
        let baseURL: URL
        let credentialFingerprint: Data
        let proxy: Proxy?

        init(baseURL: URL, key: String, proxy: Proxy?) {
            self.baseURL = baseURL
            self.credentialFingerprint = Data(SHA256.hash(data: Data(key.utf8)))
            self.proxy = proxy
        }
    }

    private struct ReadyCacheEntry: Sendable {
        let setup: EngineSetup
        let runtimeProxy: Proxy?
        let pipeline: Pipeline
    }

    public nonisolated let files: ModelFiles
    private let makeSession: @Sendable (Proxy?) -> URLSession
    private let makeTranscriber: (@Sendable (SpeechSetup, Proxy?) -> (any Transcriber)?)?
    private let idleTimeout: Duration?
    private let readyCache = OSAllocatedUnfairLock<ReadyCacheEntry?>(initialState: nil)
    private var speech: (setup: SpeechSetup, engine: any Transcriber)?
    private var qwenRuntimeProxy: Proxy?
    private var ai: (setup: AISetup, engine: any ChatModel)?
    private var sessions: [Proxy?: URLSession] = [:]
    private var primed: [PrimeKey: ContinuousClock.Instant] = [:]
    private var priming: Set<PrimeKey> = []
    private var headUnsupportedBaseURLs: Set<URL> = []
    private var idleEvictionTask: Task<Void, Never>?
    private let memoryPressureMonitor: MemoryPressureMonitor

    public init(files: ModelFiles = .standard) {
        self.init(files: files, makeSession: HTTP.session(proxy:), idleTimeout: Self.defaultIdleTimeout)
    }

    /// Whether this build can run on-device AI at all (it needs MLX's compiled Metal shaders).
    public static var canRunOnDeviceAI: Bool { MLXChatModel.canRun }

    init(files: ModelFiles, makeSession: @escaping @Sendable (Proxy?) -> URLSession,
         idleTimeout: Duration? = Engines.defaultIdleTimeout,
         makeTranscriber: (@Sendable (SpeechSetup, Proxy?) -> (any Transcriber)?)? = nil) {
        self.files = files
        self.makeSession = makeSession
        self.makeTranscriber = makeTranscriber
        self.idleTimeout = idleTimeout
        let monitor = MemoryPressureMonitor()
        self.memoryPressureMonitor = monitor
        monitor.start { [weak self] in
            guard let self else { return }
            Task { await self.unloadLocalModels() }
        }
    }

    deinit {
        idleEvictionTask?.cancel()
    }

    public func pipeline(for setup: EngineSetup, runtimeProxy: Proxy? = nil) -> Pipeline {
        var search: any SearchEngine = NoSearch()
        if let configured = setup.search {
            search = TavilySearch(key: configured.key, session: session(configured.proxy),
                                  endpoint: configured.endpoint ?? TavilySearch.endpoint)
        }
        let speechEngine = transcriber(setup.speech, runtimeProxy: runtimeProxy)
        if let qwenASR = speechEngine as? Qwen3ASRTranscriber, qwenRuntimeProxy != runtimeProxy {
            qwenRuntimeProxy = runtimeProxy
            Task { await qwenASR.updateProxy(runtimeProxy) }
        }
        let aiEngine = chatModel(setup.ai)
        scheduleIdleEvictionIfNeeded()
        return Pipeline(transcriber: speechEngine, chat: aiEngine, search: search)
    }

    /// Loads on-device models concurrently. Awaited before a job runs, so loading never counts against the AI budget.
    public func prepare(_ setup: EngineSetup, runtimeProxy: Proxy? = nil) async throws(EngineError) {
        let speechEngine = transcriber(setup.speech, runtimeProxy: runtimeProxy)
        await syncRuntimeProxy(runtimeProxy, on: speechEngine)
        let localSpeech = speechEngine as? any LocalEngine
        let localAI = chatModel(setup.ai) as? any LocalEngine
        scheduleIdleEvictionIfNeeded()
        try await loadLocal(speech: localSpeech, ai: localAI)
    }

    /// Lock-protected synchronous fast-path returning an already-prepared pipeline without hopping onto the actor.
    /// Returns nil whenever engines have not been prepared for this exact setup/proxy or after local eviction.
    public nonisolated func cachedReadyPipeline(for setup: EngineSetup, runtimeProxy: Proxy? = nil) -> Pipeline? {
        readyCache.withLock { entry in
            guard let entry, entry.setup == setup, entry.runtimeProxy == runtimeProxy else { return nil }
            return entry.pipeline
        }
    }

    /// Resets the local-model idle eviction timer off the hot path after a `cachedReadyPipeline` hit.
    public func touchIdleTimer() {
        scheduleIdleEvictionIfNeeded()
    }

    /// Single actor hop that prepares local engines (if any) and returns the ready `Pipeline`.
    public func preparedPipeline(for setup: EngineSetup, runtimeProxy: Proxy? = nil) async throws(EngineError) -> Pipeline {
        let speechEngine = transcriber(setup.speech, runtimeProxy: runtimeProxy)
        await syncRuntimeProxy(runtimeProxy, on: speechEngine)
        let aiEngine = chatModel(setup.ai)
        let localSpeech = speechEngine as? any LocalEngine
        let localAI = aiEngine as? any LocalEngine
        scheduleIdleEvictionIfNeeded()
        try await loadLocal(speech: localSpeech, ai: localAI)
        var search: any SearchEngine = NoSearch()
        if let configured = setup.search {
            search = TavilySearch(key: configured.key, session: session(configured.proxy),
                                  endpoint: configured.endpoint ?? TavilySearch.endpoint)
        }
        let pipeline = Pipeline(transcriber: speechEngine, chat: aiEngine, search: search)
        readyCache.withLock { $0 = ReadyCacheEntry(setup: setup, runtimeProxy: runtimeProxy, pipeline: pipeline) }
        return pipeline
    }

    private func loadLocal(speech localSpeech: (any LocalEngine)?, ai localAI: (any LocalEngine)?) async throws(EngineError) {
        if localSpeech == nil && localAI == nil { return }
        if let localSpeech, localAI == nil {
            try await localSpeech.load()
            return
        }
        if let localAI, localSpeech == nil {
            try await localAI.load()
            return
        }
        guard let localSpeech, let localAI else { return }
        do {
            async let loadSpeech: Void = localSpeech.load()
            async let loadAI: Void = localAI.load()
            _ = try await (loadSpeech, loadAI)
        } catch let error as EngineError {
            throw error
        } catch is CancellationError {
            throw .cancelled
        } catch {
            throw Task.isCancelled ? .cancelled : .badResponse
        }
    }

    /// Loads on-device models and opens cloud connections concurrently, so a job that follows soon pays for neither.
    /// Called at launch and whenever a recording starts; failures surface when the job runs.
    public func prewarm(_ setup: EngineSetup, runtimeProxy: Proxy? = nil) async {
        let speechEngine = transcriber(setup.speech, runtimeProxy: runtimeProxy)
        await syncRuntimeProxy(runtimeProxy, on: speechEngine)
        let aiEngine = chatModel(setup.ai)
        scheduleIdleEvictionIfNeeded()
        async let speechReady: Bool = {
            if let local = speechEngine as? any LocalEngine {
                return (try? await local.load()) != nil
            } else if case let .cloud(endpoint) = setup.speech.engine {
                await self.prime(endpoint, key: setup.speech.key, proxy: setup.speech.proxy)
                return true
            } else {
                return true
            }
        }()
        async let aiReady: Bool = {
            if let local = aiEngine as? any LocalEngine {
                return (try? await local.load()) != nil
            } else if case let .cloud(endpoint) = setup.ai.engine {
                await self.prime(endpoint, key: setup.ai.key, proxy: setup.ai.proxy)
                return true
            } else {
                return true
            }
        }()
        let (speechLoaded, aiLoaded) = await (speechReady, aiReady)
        if speechLoaded, aiLoaded,
           speech?.setup == setup.speech,
           ai?.setup == setup.ai,
           !(speechEngine is Qwen3ASRTranscriber && qwenRuntimeProxy != runtimeProxy) {
            var search: any SearchEngine = NoSearch()
            if let configured = setup.search {
                search = TavilySearch(key: configured.key, session: session(configured.proxy),
                                      endpoint: configured.endpoint ?? TavilySearch.endpoint)
            }
            let pipeline = Pipeline(transcriber: speechEngine, chat: aiEngine, search: search)
            readyCache.withLock { $0 = ReadyCacheEntry(setup: setup, runtimeProxy: runtimeProxy, pipeline: pipeline) }
        }
    }

    /// Releases cached on-device models to free RAM while keeping cloud clients intact.
    /// The next `prewarm`, `prepare`, or `pipeline` reloads transparently.
    public func unloadLocalModels() async {
        readyCache.withLock { $0 = nil }
        idleEvictionTask?.cancel()
        idleEvictionTask = nil
        var activeQwenASR: Qwen3ASRTranscriber?
        if let activeSpeech = speech, activeSpeech.setup.engine.localModel != nil {
            activeQwenASR = activeSpeech.engine as? Qwen3ASRTranscriber
            speech = nil
            qwenRuntimeProxy = nil
        }
        var unloadedMLX = false
        if let activeAI = ai, activeAI.setup.engine.isLocal {
            ai = nil
            unloadedMLX = true
        }
        if let activeQwenASR {
            await activeQwenASR.shutdown()
        }
        if unloadedMLX {
            MLXChatModel.clearCacheIfLoaded()
        }
    }

    /// Stops any active local workers and releases local model memory (for example on app exit).
    public func shutdown() async {
        await unloadLocalModels()
    }

    /// Proves the speech half works end to end: loads the model, or sends a second of silence to the service.
    public func test(_ setup: SpeechSetup, runtimeProxy: Proxy? = nil) async throws(EngineError) {
        let engine = transcriber(setup, runtimeProxy: runtimeProxy)
        await syncRuntimeProxy(runtimeProxy, on: engine)
        scheduleIdleEvictionIfNeeded()
        if let local = engine as? any LocalEngine { return try await local.load() }
        _ = try await engine.transcribe(AudioSamples(samples: [Float](repeating: 0, count: 16_000)), hints: RecognitionHints())
    }

    /// Proves the AI half works end to end: loads the model, or asks the service for a one-word reply.
    public func test(_ setup: AISetup) async throws(EngineError) {
        let engine = chatModel(setup)
        scheduleIdleEvictionIfNeeded()
        if let local = engine as? any LocalEngine { return try await local.load() }
        _ = try await engine.reply(to: Prompt(system: "Reply with the single word OK.", user: "ping", maxOutputTokens: 16))
    }

    /// The model names an OpenAI-compatible endpoint offers.
    public func models(at endpoint: CloudEndpoint, key: String, proxy: Proxy?) async throws(EngineError) -> [String] {
        try await OpenAICompatible(baseURL: endpoint.baseURL, key: key, session: session(proxy)).models()
    }

    // MARK: - Building

    private func syncRuntimeProxy(_ proxy: Proxy?, on engine: any Transcriber) async {
        guard let qwenASR = engine as? Qwen3ASRTranscriber, qwenRuntimeProxy != proxy else { return }
        qwenRuntimeProxy = proxy
        await qwenASR.updateProxy(proxy)
    }

    private func transcriber(_ setup: SpeechSetup, runtimeProxy: Proxy?) -> any Transcriber {
        if let speech, speech.setup == setup {
            return speech.engine
        }
        let previousQwenASR = speech?.engine as? Qwen3ASRTranscriber
        let engine: any Transcriber
        if let custom = makeTranscriber?(setup, runtimeProxy) {
            engine = custom
        } else {
            engine = switch setup.engine {
            case let .whisper(model):
                WhisperKitTranscriber(model: model, files: files)
            case let .qwenASR(model):
                Qwen3ASRTranscriber(model: model, files: files, proxy: runtimeProxy)
            case let .cloud(endpoint):
                CloudTranscriber(transport: transport(endpoint, key: setup.key, proxy: setup.proxy), model: endpoint.model)
            case let .volcengine(appID):
                VolcengineTranscriber(appID: appID, key: setup.key, session: session(setup.proxy))
            }
        }
        qwenRuntimeProxy = engine is Qwen3ASRTranscriber ? runtimeProxy : nil
        speech = (setup, engine)
        readyCache.withLock { $0 = nil }
        if let previousQwenASR {
            Task { await previousQwenASR.shutdown() }
        }
        return engine
    }

    private func chatModel(_ setup: AISetup) -> any ChatModel {
        if let ai, ai.setup == setup { return ai.engine }
        let wasLocalMLX = ai?.setup.engine.isLocal == true
        let engine: any ChatModel = switch setup.engine {
        case let .qwen(model):
            MLXChatModel(model: model, files: files)
        case let .cloud(endpoint):
            CloudChatModel(transport: transport(endpoint, key: setup.key, proxy: setup.proxy), model: endpoint.model,
                           dialect: CloudPreset.chat(endpoint.vendor)?.dialect ?? .standard)
        }
        ai = (setup, engine)
        readyCache.withLock { $0 = nil }
        if wasLocalMLX, !setup.engine.isLocal {
            MLXChatModel.clearCacheIfLoaded()
        }
        return engine
    }

    var hasLocalEngine: Bool {
        speech?.setup.engine.localModel != nil || ai?.setup.engine.isLocal == true
    }

    private func scheduleIdleEvictionIfNeeded() {
        idleEvictionTask?.cancel()
        idleEvictionTask = nil
        guard let idleTimeout, hasLocalEngine else { return }
        idleEvictionTask = Task { [weak self] in
            do {
                try await Task.sleep(for: idleTimeout)
            } catch {
                return
            }
            await self?.unloadLocalModels()
        }
    }

    private func transport(_ endpoint: CloudEndpoint, key: String, proxy: Proxy?) -> OpenAICompatible {
        OpenAICompatible(baseURL: endpoint.baseURL, key: key, session: session(proxy))
    }

    private func session(_ proxy: Proxy?) -> URLSession {
        if let session = sessions[proxy] { return session }
        let session = makeSession(proxy)
        sessions[proxy] = session
        return session
    }

    private func prime(_ endpoint: CloudEndpoint, key: String, proxy: Proxy?) async {
        let cacheKey = PrimeKey(baseURL: endpoint.baseURL, key: key, proxy: proxy)
        let now = ContinuousClock.now
        if let last = primed[cacheKey], last.duration(to: now) < .seconds(60) { return }
        guard priming.insert(cacheKey).inserted else { return }
        defer { priming.remove(cacheKey) }
        do {
            let preferGET = headUnsupportedBaseURLs.contains(endpoint.baseURL)
            let headRejected = try await transport(endpoint, key: key, proxy: proxy).prime(preferGET: preferGET)
            if headRejected {
                headUnsupportedBaseURLs.insert(endpoint.baseURL)
            }
            primed[cacheKey] = ContinuousClock.now
        } catch {
        }
    }
}
