import Foundation
import Hub
import MLX
import MLXLLM
import MLXLMCommon
import os
import SaidDoneCore

/// Avoids upstream `MLXLMCommon.trimPromptCache`, which only trims `cache.first` instead of every transformer layer.
struct PromptPrefixPlan: Sendable {
    static func commonPrefixLength(_ lhs: [Int], _ rhs: [Int]) -> Int {
        let limit = min(lhs.count, rhs.count)
        var count = 0
        while count < limit, lhs[count] == rhs[count] {
            count += 1
        }
        return count
    }

    /// Always leaves at least one uncached token so `TokenIterator.prepare` produces fresh logits.
    static func reusablePrefixLength(cached: [Int], next: [Int]) -> Int {
        min(commonPrefixLength(cached, next), max(0, next.count - 1))
    }

    static func trim(_ cache: [KVCache], to target: Int) -> Bool {
        guard !cache.isEmpty else { return false }
        return trimLayers(
            cache.map(\.offset),
            trimmable: cache.map(\.isTrimmable),
            to: target,
            trim: { cache[$0].trim($1) }
        ) && cache.allSatisfy { $0.offset == target }
    }

    static func trimLayers(_ offsets: [Int], trimmable: [Bool], to target: Int, trim: (Int, Int) -> Int) -> Bool {
        guard !offsets.isEmpty, offsets.count == trimmable.count, target >= 0 else { return false }
        guard trimmable.allSatisfy({ $0 }) else { return false }
        guard let firstOffset = offsets.first, offsets.allSatisfy({ $0 == firstOffset && $0 >= target }) else {
            return false
        }
        for index in offsets.indices {
            let delta = offsets[index] - target
            if delta > 0 {
                let trimmed = trim(index, delta)
                guard trimmed == delta else { return false }
            }
        }
        return true
    }
}

/// Synchronized via `Stream().synchronize()` before moving `[KVCache]` across actor boundaries.
private final class PrefixCacheBox: @unchecked Sendable {
    let tokens: [Int]
    let cache: [KVCache]

    init(tokens: [Int], cache: [KVCache]) {
        self.tokens = tokens
        self.cache = cache
    }
}

/// On-device chat via MLX. Loads once, however many callers ask at the same time.
actor MLXChatModel: StreamingChatModel, LocalEngine {
    static let gpuCacheLimitBytes = 20 * 1024 * 1024
    private static let loaded = OSAllocatedUnfairLock(initialState: false)

    private let model: QwenModel
    private let files: ModelFiles
    private var loading: Task<ModelContainer, any Error>?
    private var prefixCache: PrefixCacheBox?

    init(model: QwenModel, files: ModelFiles) {
        self.model = model
        self.files = files
    }

    func load() async throws(EngineError) { _ = try await container() }

    func reply(to prompt: Prompt) async throws(EngineError) -> String {
        try await streamReply(to: prompt, onDelta: { _ in })
    }

    static func streamDelta(previous: String, decoded: String) -> String? {
        guard !decoded.hasSuffix("\u{fffd}"), decoded.utf8.count > previous.utf8.count else { return nil }
        if decoded.utf8.starts(with: previous.utf8) {
            let start = decoded.utf8.index(decoded.utf8.startIndex, offsetBy: previous.utf8.count)
            let delta = String(decoding: decoded.utf8[start...], as: UTF8.self)
            return delta.isEmpty ? nil : delta
        }
        if decoded.unicodeScalars.count > previous.unicodeScalars.count {
            let delta = String(decoded.unicodeScalars.dropFirst(previous.unicodeScalars.count))
            return delta.isEmpty ? nil : delta
        }
        return nil
    }

    func streamReply(to prompt: Prompt, onDelta: @escaping @Sendable (String) -> Void) async throws(EngineError) -> String {
        let container = try await container()
        let parameters = GenerateParameters(maxTokens: prompt.maxOutputTokens, temperature: 0)
        let cachedPrefix = self.prefixCache
        self.prefixCache = nil
        do {
            let (output, updatedCache): (String, PrefixCacheBox?) = try await container.perform { context in
                // Hybrid Qwen3 builds think unless the chat template is told not to; other templates ignore the flag.
                let fullInput = try await context.processor.prepare(input: UserInput(
                    chat: [.system(prompt.system), .user(prompt.user)],
                    additionalContext: ["enable_thinking": false]))
                let fullTokens = fullInput.text.tokens.asArray(Int.self)

                let cache: [KVCache]
                let evalInput: LMInput
                if let cachedPrefix,
                   !cachedPrefix.cache.isEmpty,
                   cachedPrefix.cache.allSatisfy({ $0.offset == cachedPrefix.tokens.count }) {
                    let reusable = PromptPrefixPlan.reusablePrefixLength(cached: cachedPrefix.tokens, next: fullTokens)
                    if reusable > 0, PromptPrefixPlan.trim(cachedPrefix.cache, to: reusable) {
                        cache = cachedPrefix.cache
                        evalInput = LMInput(tokens: MLXArray(Array(fullTokens[reusable...])))
                    } else {
                        cache = context.model.newCache(parameters: parameters)
                        evalInput = fullInput
                    }
                } else {
                    cache = context.model.newCache(parameters: parameters)
                    evalInput = fullInput
                }

                let iterator = try TokenIterator(
                    input: evalInput,
                    model: context.model,
                    cache: cache,
                    parameters: parameters
                )
                var synchronized = false
                defer {
                    if !synchronized {
                        Stream().synchronize()
                    }
                }

                let additionalEOSTokenIds = Set(
                    context.configuration.extraEOSTokens.compactMap {
                        context.tokenizer.convertTokenToId($0)
                    }
                )
                var generatedTokens: [Int] = []
                var segmentTokens: [Int] = []
                var segmentText = ""
                var wasCancelled = false

                for token in iterator {
                    if Task.isCancelled {
                        wasCancelled = true
                        break
                    }
                    if token == context.tokenizer.unknownTokenId
                        || token == context.tokenizer.eosTokenId
                        || additionalEOSTokenIds.contains(token) {
                        break
                    }
                    generatedTokens.append(token)
                    segmentTokens.append(token)
                    let decoded = context.tokenizer.decode(tokens: segmentTokens)
                    if let delta = Self.streamDelta(previous: segmentText, decoded: decoded) {
                        onDelta(delta)
                        if decoded.hasSuffix("\n") {
                            segmentTokens = [token]
                            segmentText = context.tokenizer.decode(tokens: segmentTokens)
                        } else {
                            segmentText = decoded
                        }
                    }
                }

                Stream().synchronize()
                synchronized = true

                if wasCancelled || Task.isCancelled {
                    throw CancellationError()
                }

                let output = context.tokenizer.decode(tokens: generatedTokens)
                var nextPrefixCache: PrefixCacheBox?
                if !fullTokens.isEmpty, PromptPrefixPlan.trim(cache, to: fullTokens.count) {
                    nextPrefixCache = PrefixCacheBox(tokens: fullTokens, cache: cache)
                }
                return (output, nextPrefixCache)
            }
            if self.prefixCache == nil {
                self.prefixCache = updatedCache
            }
            return output
        } catch {
            throw (Task.isCancelled || error is CancellationError) ? .cancelled : .badResponse
        }
    }

    private func container() async throws(EngineError) -> ModelContainer {
        guard Self.canRun else { throw .unsupported }
        guard files.isInstalled(.qwen(model)) else { throw .modelMissing }
        let task = loading ?? Task { [model, files] in
            let container = try await LLMModelFactory.shared.loadContainer(
                hub: HubApi(downloadBase: files.root, useOfflineMode: true),
                configuration: ModelConfiguration(directory: files.folder(.qwen(model))))
            MLX.GPU.set(cacheLimit: Self.gpuCacheLimitBytes)
            Self.loaded.withLock { $0 = true }
            return container
        }
        loading = task
        do {
            return try await task.value
        } catch {
            loading = nil
            prefixCache = nil
            throw Task.isCancelled ? .cancelled : .modelMissing
        }
    }

    static func clearCacheIfLoaded() {
        guard Self.canRun, loaded.withLock({ $0 }) else { return }
        MLX.GPU.clearCache()
    }

    /// MLX needs its compiled Metal shaders, which Xcode builds into mlx-swift_Cmlx.bundle and SwiftPM alone does
    /// not; without them MLX aborts the process on its first GPU call. These are the places MLX looks.
    static let canRun: Bool = {
        let binary = Bundle.main.executableURL?.deletingLastPathComponent()
        let colocated = ["mlx.metallib", "Resources/mlx.metallib"].compactMap { binary?.appending(path: $0) }
        if colocated.contains(where: { FileManager.default.fileExists(atPath: $0.path) }) { return true }
        return ([Bundle.main.bundleURL] + Bundle.allBundles.compactMap(\.resourceURL)).contains { root in
            Bundle(url: root.appending(path: "mlx-swift_Cmlx.bundle"))?.url(forResource: "default",
                                                                          withExtension: "metallib") != nil
        }
    }()

    static func download(_ model: QwenModel, into files: ModelFiles, endpoint: String,
                         progress: @escaping @Sendable (Double) -> Void) async throws {
        _ = try await HubApi(downloadBase: files.root, endpoint: endpoint)
            .snapshot(from: Hub.Repo(id: model.rawValue), matching: ["*.safetensors", "*.json", "*.jinja"]) {
                progress($0.fractionCompleted)
            }
    }
}
