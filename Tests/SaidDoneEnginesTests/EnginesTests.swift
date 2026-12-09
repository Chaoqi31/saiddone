import AVFoundation
import Foundation
import SaidDoneCore
import Testing
@preconcurrency import WhisperKit
@testable import SaidDoneEngines

private func tone(seconds: Double, rate: Double = 16_000) -> AudioSamples {
    AudioSamples(samples: (0..<Int(seconds * rate)).map { Float(sin(Double($0) * 2 * .pi * 440 / rate) * 0.5) },
                 sampleRate: rate)
}

private func rms(_ samples: [Float]) -> Float {
    (samples.reduce(0) { $0 + $1 * $1 } / Float(max(1, samples.count))).squareRoot()
}

private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "SaidDoneTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

struct AudioCodecTests {
    @Test func m4aIsSmallAndRoundTrips() throws {
        let audio = tone(seconds: 10)
        let data = try AudioCodec.m4a(audio)
        #expect(data.count < audio.wavData().count / 4)

        let url = try temporaryDirectory().appending(path: "a.m4a")
        try data.write(to: url)
        let decoded = try AudioCodec.read(url)
        #expect(abs(decoded.duration - 10) < 0.1)
        #expect(abs(rms(decoded.samples) - rms(audio.samples)) < 0.05)
    }

    @Test func readsAnyRateAndLayoutAs16kMono() throws {
        let url = try temporaryDirectory().appending(path: "stereo.wav")
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 2, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100)!
        buffer.frameLength = 44_100
        let source = tone(seconds: 1, rate: 44_100).samples
        for channel in 0..<2 { source.withUnsafeBufferPointer { buffer.floatChannelData![channel].update(from: $0.baseAddress!, count: 44_100) } }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }
        let decoded = try AudioCodec.read(url)
        #expect(decoded.sampleRate == 16_000)
        #expect(abs(decoded.duration - 1) < 0.05)
        #expect(rms(decoded.samples) > 0.3)
    }
}

struct EnginesTests {
    private func setup(_ speech: SpeechEngine, _ ai: AIEngine, key: String = "k1") -> EngineSetup {
        EngineSetup(speech: SpeechSetup(speech, key: key, proxy: nil), ai: AISetup(ai, key: key, proxy: nil))
    }

    private let deepseek = AIEngine.cloud(CloudPreset.deepseek.defaultEndpoint)

    @Test func eachHalfStaysWarmUntilItsOwnInputsChange() async throws {
        let engines = Engines(files: ModelFiles(root: try temporaryDirectory()))
        let first = await engines.pipeline(for: setup(.whisper(.largeV3Turbo), deepseek, key: "k1"))
        let newKey = await engines.pipeline(for: setup(.whisper(.largeV3Turbo), deepseek, key: "k2"))
        let newSpeech = await engines.pipeline(for: setup(.whisper(.largeV3TurboCompact), deepseek, key: "k2"))
        let ids = (first: ObjectIdentifier(first.transcriber as AnyObject), newKeyT: ObjectIdentifier(newKey.transcriber as AnyObject),
                   newKeyC: ObjectIdentifier(newKey.chat as AnyObject), newSpeechC: ObjectIdentifier(newSpeech.chat as AnyObject),
                   newSpeechT: ObjectIdentifier(newSpeech.transcriber as AnyObject))
        #expect(ids.first == ids.newKeyT, "a new AI key keeps the speech model")
        #expect(ids.newKeyC != ids.newKeyT)
        #expect(ids.newKeyC == ids.newSpeechC)
        #expect(ids.newKeyT != ids.newSpeechT)
    }

    @Test func localSetupsIgnoreKeysAndProxies() {
        let proxy = Proxy(host: "127.0.0.1", port: 7890)
        #expect(SpeechSetup(.whisper(.largeV3), key: "x", proxy: proxy) == SpeechSetup(.whisper(.largeV3), key: "", proxy: nil))
        #expect(SpeechSetup(.qwenASR(.qwen3_1_7B_8bit), key: "x", proxy: proxy)
                == SpeechSetup(.qwenASR(.qwen3_1_7B_8bit), key: "", proxy: nil))
        #expect(AISetup(.qwen(.qwen3_4B), key: "x", proxy: proxy) == AISetup(.qwen(.qwen3_4B), key: "", proxy: nil))
        #expect(AISetup(deepseek, key: "x", proxy: proxy) != AISetup(deepseek, key: "", proxy: nil))
    }

    @Test func changingRuntimeProxyKeepsQwenASRInstanceWarm() async throws {
        let engines = Engines(files: ModelFiles(root: try temporaryDirectory()),
                              makeSession: HTTP.session(proxy:),
                              idleTimeout: nil)
        let qwenSetup = setup(.qwenASR(.qwen3_1_7B_8bit), deepseek, key: "k1")
        let first = await engines.pipeline(for: qwenSetup, runtimeProxy: nil)
        let second = await engines.pipeline(for: qwenSetup, runtimeProxy: Proxy(host: "127.0.0.1", port: 7890))
        #expect(ObjectIdentifier(first.transcriber as AnyObject) == ObjectIdentifier(second.transcriber as AnyObject))
    }

    @Test func setupsTakeEachHalfsOwnKey() {
        var prefs = Preferences()
        prefs.speech = .volcengine(appID: "")
        let setup = EngineSetup(prefs) { $0 == .volcengine ? "volc" : $0 == "deepseek" ? "ds" : "" }
        #expect(setup.speech.key == "volc")
        #expect(setup.ai.key == "ds")
    }

    @Test func missingLocalModelsFailPreparation() async throws {
        let engines = Engines(files: ModelFiles(root: try temporaryDirectory()))
        #expect(await failure { try await engines.prepare(setup(.whisper(.largeV3Turbo), deepseek)) } == .modelMissing)
        #expect(await failure { try await engines.prepare(setup(.qwenASR(.qwen3_1_7B_8bit), deepseek)) } == .modelMissing)
        // A SwiftPM test build has no MLX shaders, so it must refuse before touching MLX, which would abort.
        #expect(await failure { try await engines.test(AISetup(.qwen(.qwen3_4B), key: "", proxy: nil)) }
                == (Engines.canRunOnDeviceAI ? .modelMissing : .unsupported))
    }

    @Test func testingACloudHalfSendsARealRequest() async throws {
        let server = StubServer { received in
            received.request.value(forHTTPHeaderField: "Authorization") == "Bearer good"
                ? .json(["choices": [["message": ["content": "OK"]]]]) : .http(401)
        }
        let engines = Engines(files: ModelFiles(root: try temporaryDirectory()), makeSession: { _ in server.session })
        let endpoint = CloudEndpoint(vendor: "deepseek", baseURL: server.baseURL, model: "deepseek-flash")
        #expect(await failure { try await engines.test(AISetup(.cloud(endpoint), key: "good", proxy: nil)) } == nil)
        #expect(await failure { try await engines.test(AISetup(.cloud(endpoint), key: "bad", proxy: nil)) } == .unauthorized)
    }

    @Test func unloadLocalModelsReleasesLocalButKeepsCloudAndReloadsTransparently() async throws {
        let engines = Engines(files: ModelFiles(root: try temporaryDirectory()),
                              makeSession: HTTP.session(proxy:),
                              idleTimeout: nil)
        let mixed = setup(.whisper(.largeV3Turbo), deepseek, key: "k1")
        let first = await engines.pipeline(for: mixed)
        let firstSpeechID = ObjectIdentifier(first.transcriber as AnyObject)
        let firstAIID = ObjectIdentifier(first.chat as AnyObject)

        await engines.unloadLocalModels()

        let afterUnload = await engines.pipeline(for: mixed)
        #expect(ObjectIdentifier(afterUnload.transcriber as AnyObject) != firstSpeechID,
                "local speech model should be evicted and recreated transparently")
        #expect(ObjectIdentifier(afterUnload.chat as AnyObject) == firstAIID,
                "cloud AI client should remain intact across local model eviction")
    }

    @Test func idleEvictionUnloadsLocalModelsAfterInactivity() async throws {
        let engines = Engines(files: ModelFiles(root: try temporaryDirectory()),
                              makeSession: HTTP.session(proxy:),
                              idleTimeout: .milliseconds(60))
        let localOnly = setup(.whisper(.largeV3Turbo), .qwen(.qwen3_4B))
        let first = await engines.pipeline(for: localOnly)
        let speechID = ObjectIdentifier(first.transcriber as AnyObject)
        let aiID = ObjectIdentifier(first.chat as AnyObject)

        for _ in 0..<40 where await engines.hasLocalEngine {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(await !engines.hasLocalEngine)

        let reloaded = await engines.pipeline(for: localOnly)
        #expect(ObjectIdentifier(reloaded.transcriber as AnyObject) != speechID)
        #expect(ObjectIdentifier(reloaded.chat as AnyObject) != aiID)
    }

    @Test func primeCachesOnlyOn2xxAndKeysByCredentialFingerprint() async throws {
        let server = StubServer { received in
            switch received.request.value(forHTTPHeaderField: "Authorization") {
            case "Bearer good-1", "Bearer good-2":
                return .json(["data": [["id": "m1"]]])
            default:
                return .http(401)
            }
        }
        let engines = Engines(files: ModelFiles(root: try temporaryDirectory()),
                              makeSession: { _ in server.session },
                              idleTimeout: nil)
        let endpoint = CloudEndpoint(vendor: "deepseek", baseURL: server.baseURL, model: "m1")
        let speech = SpeechSetup(.volcengine(appID: ""), key: "", proxy: nil)

        await engines.prewarm(EngineSetup(speech: speech, ai: AISetup(.cloud(endpoint), key: "partial", proxy: nil)))
        #expect(server.received.count == 1)

        await engines.prewarm(EngineSetup(speech: speech, ai: AISetup(.cloud(endpoint), key: "good-1", proxy: nil)))
        #expect(server.received.count == 2)

        await engines.prewarm(EngineSetup(speech: speech, ai: AISetup(.cloud(endpoint), key: "good-1", proxy: nil)))
        #expect(server.received.count == 2)

        await engines.prewarm(EngineSetup(speech: speech, ai: AISetup(.cloud(endpoint), key: "good-2", proxy: nil)))
        #expect(server.received.count == 3)
        #expect(server.received.allSatisfy { $0.request.httpMethod == "HEAD" })
    }

    @Test func primeFallsBackFrom405HeadToGetAndRemembersHost() async throws {
        let server = StubServer { received in
            if received.request.httpMethod == "HEAD" { return .http(405) }
            return .json(["data": [["id": "m1"]]])
        }
        let engines = Engines(files: ModelFiles(root: try temporaryDirectory()),
                              makeSession: { _ in server.session },
                              idleTimeout: nil)
        let endpoint = CloudEndpoint(vendor: "zhipu", baseURL: server.baseURL, model: "glm-5.3-flash")
        let speech = SpeechSetup(.volcengine(appID: ""), key: "", proxy: nil)

        await engines.prewarm(EngineSetup(speech: speech, ai: AISetup(.cloud(endpoint), key: "k1", proxy: nil)))
        #expect(server.received.map(\.request.httpMethod) == ["HEAD", "GET"])

        // Switching key misses prime TTL cache, but host remembers HEAD is unsupported and sends GET directly.
        await engines.prewarm(EngineSetup(speech: speech, ai: AISetup(.cloud(endpoint), key: "k2", proxy: nil)))
        #expect(server.received.map(\.request.httpMethod) == ["HEAD", "GET", "GET"])
    }

    @Test func cachedReadyPipelineHitsAfterPrepareAndInvalidatesOnEvictOrSetupChange() async throws {
        let server = StubServer { _ in .json(["choices": [["message": ["content": "ok"]]]]) }
        let engines = Engines(files: ModelFiles(root: try temporaryDirectory()),
                              makeSession: { _ in server.session },
                              idleTimeout: nil)
        let endpoint = CloudEndpoint(vendor: "openai", baseURL: server.baseURL, model: "m1")
        let setup1 = EngineSetup(
            speech: SpeechSetup(.cloud(endpoint), key: "k1", proxy: nil),
            ai: AISetup(.cloud(endpoint), key: "k1", proxy: nil)
        )
        let setup2 = EngineSetup(
            speech: SpeechSetup(.cloud(endpoint), key: "k2", proxy: nil),
            ai: AISetup(.cloud(endpoint), key: "k2", proxy: nil)
        )
        #expect(engines.cachedReadyPipeline(for: setup1) == nil)
        _ = try await engines.preparedPipeline(for: setup1)
        #expect(engines.cachedReadyPipeline(for: setup1) != nil)
        #expect(engines.cachedReadyPipeline(for: setup2) == nil)
        #expect(engines.cachedReadyPipeline(for: setup1, runtimeProxy: Proxy(host: "127.0.0.1", port: 7890)) == nil)
        await engines.unloadLocalModels()
        #expect(engines.cachedReadyPipeline(for: setup1) == nil)
    }
}

struct WhisperKitOptionsTests {
    @Test func decodingOptionsAdaptToAudioDuration() {
        let subSecond = AudioSamples(samples: [Float](repeating: 0, count: Int(0.5 * 16_000)))
        let subSecondOpts = WhisperKitTranscriber.decodingOptions(for: subSecond, hints: RecognitionHints(language: .chinese))
        #expect(subSecondOpts.windowClipTime == 0)
        #expect(subSecondOpts.withoutTimestamps == true)
        #expect(subSecondOpts.temperatureFallbackCount == 2)
        #expect(subSecondOpts.chunkingStrategy == nil)

        let shortAudio = AudioSamples(samples: [Float](repeating: 0, count: Int(10 * 16_000)))
        let shortOpts = WhisperKitTranscriber.decodingOptions(for: shortAudio, hints: RecognitionHints(language: .chinese))
        #expect(shortOpts.windowClipTime == 0)
        #expect(shortOpts.withoutTimestamps == true)
        #expect(shortOpts.temperatureFallbackCount == 2)
        #expect(shortOpts.chunkingStrategy == nil)
        #expect(shortOpts.language == "zh")
        #expect(shortOpts.detectLanguage == false)

        let midAudio = AudioSamples(samples: [Float](repeating: 0, count: Int(29 * 16_000)))
        let midOpts = WhisperKitTranscriber.decodingOptions(for: midAudio, hints: RecognitionHints())
        #expect(midOpts.windowClipTime == 0)
        #expect(midOpts.withoutTimestamps == false)
        #expect(midOpts.temperatureFallbackCount == 2)
        #expect(midOpts.chunkingStrategy == nil)
        #expect(midOpts.detectLanguage == true)

        let longAudio = AudioSamples(samples: [Float](repeating: 0, count: Int(45 * 16_000)))
        let longOpts = WhisperKitTranscriber.decodingOptions(for: longAudio, hints: RecognitionHints())
        #expect(longOpts.windowClipTime == 0)
        #expect(longOpts.withoutTimestamps == false)
        #expect(longOpts.temperatureFallbackCount == 2)
        #expect(longOpts.chunkingStrategy == .vad)
    }

    @Test func loadErrorsDistinguishMissingModelsFromInitFailures() {
        #expect(WhisperKitTranscriber.mapLoadError(WhisperError.modelsUnavailable("missing")) == .modelMissing)
        #expect(WhisperKitTranscriber.mapLoadError(WhisperError.tokenizerUnavailable("missing")) == .modelMissing)
        #expect(WhisperKitTranscriber.mapLoadError(CocoaError(.fileReadNoSuchFile)) == .modelMissing)
        #expect(WhisperKitTranscriber.mapLoadError(CancellationError()) == .cancelled)

        let initError = WhisperKitTranscriber.mapLoadError(WhisperError.initializationError("CoreML compile failed"))
        if case let .rejected(reason) = initError {
            #expect(reason.contains("CoreML compile failed"))
        } else {
            Issue.record("expected .rejected for non-missing init error, got \(initError)")
        }
    }
}

struct ModelFilesTests {
    @Test func aModelIsInstalledOnlyOnceMarkedComplete() throws {
        let files = ModelFiles(root: try temporaryDirectory())
        let model = LocalModel.whisper(.largeV3Turbo)
        try FileManager.default.createDirectory(at: files.folder(model), withIntermediateDirectories: true)
        #expect(files.installed().isEmpty, "a partial download is not installed")
        try Data().write(to: files.folder(model).appending(path: ".saiddone-complete"))
        #expect(files.installed() == [model])
        try files.remove(model)
        #expect(files.installed().isEmpty)
        try files.remove(model)
    }

    @Test func foldersFollowTheHubLayout() {
        let files = ModelFiles(root: URL(filePath: "/m"))
        #expect(files.folder(.whisper(.largeV3Turbo)).path
                == "/m/models/argmaxinc/whisperkit-coreml/openai_whisper-large-v3-v20240930_turbo")
        #expect(files.folder(.qwen(.qwen3_4B)).path == "/m/models/mlx-community/Qwen3-4B-Instruct-2507-4bit")
        #expect(files.folder(.qwenASR(.qwen3_1_7B_8bit)).path == "/m/models/mlx-community/Qwen3-ASR-1.7B-8bit")
    }

    @Test func externalHubSnapshotResolvesReadOnlyAndAdoptsExplicitly() throws {
        let root = try temporaryDirectory()
        let snapshot = root.appending(path: "hub/models--mlx-community--Qwen3-ASR-1.7B-8bit/snapshots/abc")
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: snapshot.appending(path: "config.json"))
        try Data("weights".utf8).write(to: snapshot.appending(path: "model.safetensors"))
        let modelsRoot = root.appending(path: "Models")
        let files = ModelFiles(root: modelsRoot, adoptsExternalModels: true,
                               externalASR: QwenASRLocator(roots: [root.appending(path: "hub")]))
        let model = LocalModel.qwenASR(.qwen3_1_7B_8bit)

        #expect(files.isInstalled(model))
        #expect(!FileManager.default.fileExists(atPath: modelsRoot.path))
        #expect(!ModelFiles.isSymlink(files.folder(model)))
        #expect(files.qwenASRDirectory(.qwen3_1_7B_8bit)?.standardizedFileURL.path == snapshot.standardizedFileURL.path)

        #expect(files.adoptExternal(.qwen3_1_7B_8bit))
        #expect(ModelFiles.isSymlink(files.folder(model)))
        #expect(files.folder(model).resolvingSymlinksInPath().standardizedFileURL.path == snapshot.standardizedFileURL.path)

        try files.remove(model)
        #expect(!files.isInstalled(model))
    }

    @Test func hasWeightsRequiresConfigAndSupportsShardedWeights() throws {
        let root = try temporaryDirectory()
        let single = root.appending(path: "single")
        try FileManager.default.createDirectory(at: single, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: single.appending(path: "model.safetensors"))
        #expect(!ModelFiles.hasWeights(single), "missing config.json must not pass")
        try Data("{}".utf8).write(to: single.appending(path: "config.json"))
        #expect(ModelFiles.hasWeights(single))

        let sharded = root.appending(path: "hub/models--mlx-community--Qwen3-ASR-1.7B-8bit/snapshots/sharded")
        try FileManager.default.createDirectory(at: sharded, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: sharded.appending(path: "config.json"))
        #expect(!ModelFiles.hasWeights(sharded), "config.json without weights must not pass")
        try Data("{\"weight_map\":{}}".utf8).write(to: sharded.appending(path: "model.safetensors.index.json"))
        #expect(ModelFiles.hasWeights(sharded))

        let files = ModelFiles(root: root.appending(path: "Models"), adoptsExternalModels: true,
                               externalASR: QwenASRLocator(roots: [root.appending(path: "hub")]))
        #expect(files.isInstalled(.qwenASR(.qwen3_1_7B_8bit)))
    }

    @Test func standardLocatorHasNoHardcodedSGLangPathAndHonorsEnvOverride() throws {
        let custom = try temporaryDirectory().appending(path: "custom-asr-cache")
        let locator = QwenASRLocator.standard(environment: ["SAIDDONE_QWEN_ASR_CACHE_DIR": custom.path])
        #expect(locator.roots.first?.standardizedFileURL.path == custom.standardizedFileURL.path)
        #expect(!locator.roots.contains { $0.path.contains("SGLang Omni") })
        #expect(locator.roots.contains { $0.path.hasSuffix("/.cache/huggingface/hub") })
    }

    @Test func proxyDownloadSessionAppliesProxyAndDownloadsMatchedFiles() async throws {
        let proxy = Proxy(host: "127.0.0.1", port: 7890)
        let downloadSession = HTTP.downloadSession(proxy: proxy)
        defer { downloadSession.finishTasksAndInvalidate() }
        let dict = try #require(downloadSession.configuration.connectionProxyDictionary)
        #expect(dict[kCFNetworkProxiesHTTPProxy as String] as? String == "127.0.0.1")
        #expect(dict[kCFNetworkProxiesHTTPPort as String] as? Int == 7890)
        #expect(dict[kCFNetworkProxiesHTTPSProxy as String] as? String == "127.0.0.1")
        #expect(dict[kCFNetworkProxiesHTTPSPort as String] as? Int == 7890)

        let server = StubServer { received in
            let path = received.request.url?.path ?? ""
            if path.hasSuffix("/api/models/mlx-community/Qwen3-ASR-1.7B-8bit/revision/main") {
                return .json([
                    "siblings": [
                        ["rfilename": "config.json"],
                        ["rfilename": "model.safetensors"],
                        ["rfilename": "README.md"],
                    ],
                ])
            }
            if path.hasSuffix("/resolve/main/config.json") {
                return .http(200, body: Data("{\"ok\":true}".utf8))
            }
            if path.hasSuffix("/resolve/main/model.safetensors") {
                return .http(200, body: Data("weights".utf8))
            }
            return .http(404)
        }
        let files = ModelFiles(root: try temporaryDirectory())
        try await files.downloadViaSession(.qwenASR(.qwen3_1_7B_8bit),
                                           endpoint: "https://\(server.host)",
                                           session: server.session) { _ in }
        let folder = files.folder(.qwenASR(.qwen3_1_7B_8bit))
        #expect(ModelFiles.hasWeights(folder))
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "README.md").path))
    }

    @Test func danglingQwenASRSymlinkRecoversOnAdoptionAndDownload() async throws {
        let root = try temporaryDirectory()
        let fm = FileManager.default
        let deadTarget = root.appending(path: "deleted-external-app/snapshots/dead")
        let model = LocalModel.qwenASR(.qwen3_1_7B_8bit)

        let snapshot = root.appending(path: "hub/models--mlx-community--Qwen3-ASR-1.7B-8bit/snapshots/fresh")
        try fm.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: snapshot.appending(path: "config.json"))
        try Data("weights".utf8).write(to: snapshot.appending(path: "model.safetensors"))

        let adoptFiles = ModelFiles(root: root.appending(path: "ModelsAdopt"), adoptsExternalModels: true,
                                    externalASR: QwenASRLocator(roots: [root.appending(path: "hub")]))
        let adoptFolder = adoptFiles.folder(model)
        try fm.createDirectory(at: adoptFolder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: adoptFolder, withDestinationURL: deadTarget)
        #expect(ModelFiles.isBrokenSymlink(adoptFolder))
        #expect(adoptFiles.adoptExternal(.qwen3_1_7B_8bit))
        #expect(ModelFiles.isSymlink(adoptFolder))
        #expect(adoptFolder.resolvingSymlinksInPath().standardizedFileURL.path == snapshot.standardizedFileURL.path)
        #expect(adoptFiles.isInstalled(model))

        let downloadFiles = ModelFiles(root: root.appending(path: "ModelsDownload"))
        let downloadFolder = downloadFiles.folder(model)
        try fm.createDirectory(at: downloadFolder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: downloadFolder, withDestinationURL: deadTarget)
        #expect(!downloadFiles.isInstalled(model))
        #expect(ModelFiles.isSymlink(downloadFolder), "read-only install check must not mutate disk")

        downloadFiles.prepareFolder(for: model)
        #expect(!ModelFiles.isSymlink(downloadFolder))
        try fm.createDirectory(at: downloadFolder, withIntermediateDirectories: true)
        try fm.removeItem(at: downloadFolder)

        try fm.createSymbolicLink(at: downloadFolder, withDestinationURL: deadTarget)
        let server = StubServer { received in
            let path = received.request.url?.path ?? ""
            if path.hasSuffix("/api/models/mlx-community/Qwen3-ASR-1.7B-8bit/revision/main") {
                return .json(["siblings": [["rfilename": "config.json"], ["rfilename": "model.safetensors"]]])
            }
            if path.hasSuffix("/resolve/main/config.json") { return .http(200, body: Data("{}".utf8)) }
            if path.hasSuffix("/resolve/main/model.safetensors") { return .http(200, body: Data("weights".utf8)) }
            return .http(404)
        }
        try await downloadFiles.downloadViaSession(model, endpoint: "https://\(server.host)", session: server.session) { _ in }
        #expect(!ModelFiles.isSymlink(downloadFolder))
        #expect(ModelFiles.hasWeights(downloadFolder))
    }
}

struct PromptPrefixPlanTests {
    @Test func reusablePrefixLengthAlwaysLeavesAtLeastOneUncachedToken() {
        let system = Array(1...400)
        let promptA = system + [501, 502, 503]
        let promptB = system + [601, 602]

        #expect(PromptPrefixPlan.commonPrefixLength(promptA, promptB) == 400)
        #expect(PromptPrefixPlan.reusablePrefixLength(cached: promptA, next: promptB) == 400)

        #expect(PromptPrefixPlan.reusablePrefixLength(cached: promptA, next: promptA) == promptA.count - 1)
        #expect(PromptPrefixPlan.reusablePrefixLength(cached: promptA, next: system) == system.count - 1)
        #expect(PromptPrefixPlan.reusablePrefixLength(cached: [42], next: [42]) == 0)
        #expect(PromptPrefixPlan.reusablePrefixLength(cached: [], next: [1, 2]) == 0)
        #expect(PromptPrefixPlan.reusablePrefixLength(cached: [1, 2], next: []) == 0)
        #expect(PromptPrefixPlan.reusablePrefixLength(cached: [1, 2], next: [9, 2]) == 0)
    }

    @Test func trimLayersTrimsEveryLayerAcross32LayersAndRejectsInvalidStates() {
        var layerOffsets = Array(repeating: 520, count: 32)
        let trimmable = Array(repeating: true, count: 32)
        var trimCalls: [(Int, Int)] = []
        let ok = PromptPrefixPlan.trimLayers(layerOffsets, trimmable: trimmable, to: 450) { layer, count in
            trimCalls.append((layer, count))
            let actual = min(layerOffsets[layer], count)
            layerOffsets[layer] -= actual
            return actual
        }
        #expect(ok)
        #expect(trimCalls.count == 32)
        #expect(trimCalls.allSatisfy { $0.1 == 70 })
        #expect(layerOffsets.allSatisfy { $0 == 450 })

        var zeroCalls = 0
        #expect(PromptPrefixPlan.trimLayers(layerOffsets, trimmable: trimmable, to: 450) { _, _ in
            zeroCalls += 1
            return 0
        })
        #expect(zeroCalls == 0)

        var mixedTrimmable = Array(repeating: true, count: 32)
        mixedTrimmable[15] = false
        var mutated = false
        #expect(!PromptPrefixPlan.trimLayers(Array(repeating: 500, count: 32), trimmable: mixedTrimmable, to: 400) { _, _ in
            mutated = true
            return 100
        })
        #expect(!mutated)

        var uneven = Array(repeating: 500, count: 32)
        uneven[17] = 499
        #expect(!PromptPrefixPlan.trimLayers(uneven, trimmable: trimmable, to: 400) { _, _ in
            mutated = true
            return 100
        })
        #expect(!mutated)

        #expect(!PromptPrefixPlan.trimLayers(Array(repeating: 300, count: 4),
                                             trimmable: Array(repeating: true, count: 4), to: 400) { _, _ in
            mutated = true
            return 0
        })
        #expect(!mutated)

        #expect(!PromptPrefixPlan.trimLayers([500, 500, 500], trimmable: [true, true, true], to: 450) { layer, count in
            layer == 1 ? count - 1 : count
        })

        #expect(!PromptPrefixPlan.trimLayers([], trimmable: [], to: 0) { _, _ in 0 })
        #expect(!PromptPrefixPlan.trimLayers([10], trimmable: [true], to: -1) { _, _ in 0 })
    }

    @Test func streamDeltaHandlesCombiningMarksZWJEmojiAndIncompleteUTF8() {
        #expect(MLXChatModel.streamDelta(previous: "e", decoded: "e\u{0301}") == "\u{0301}")
        #expect(MLXChatModel.streamDelta(previous: "👋", decoded: "👋🏽") == "\u{1F3FD}")

        var assembled = ""
        let stages = ["👨", "👨\u{200D}", "👨\u{200D}👩", "👨\u{200D}👩\u{200D}👧"]
        var previous = ""
        for decoded in stages {
            if let delta = MLXChatModel.streamDelta(previous: previous, decoded: decoded) {
                assembled += delta
                previous = decoded
            }
        }
        #expect(assembled == "👨‍👩‍👧")

        #expect(MLXChatModel.streamDelta(previous: "你", decoded: "你\u{fffd}") == nil)
        #expect(MLXChatModel.streamDelta(previous: "你", decoded: "你好") == "好")
        #expect(MLXChatModel.streamDelta(previous: "hi", decoded: "hi") == nil)
    }
}
