import Foundation
import SaidDoneCore
@preconcurrency import WhisperKit

/// On-device speech via WhisperKit (Core ML). Loads once, however many callers ask at the same time.
actor WhisperKitTranscriber: Transcriber, LocalEngine {
    private let model: WhisperModel
    private let files: ModelFiles
    private var loading: Task<Loaded, any Error>?
    private var cachedPrompt: (text: String, tokens: [Int])?

    /// WhisperKit is not Sendable; the instance never leaves this actor.
    private struct Loaded: @unchecked Sendable { let kit: WhisperKit }

    init(model: WhisperModel, files: ModelFiles) {
        self.model = model
        self.files = files
    }

    func load() async throws(EngineError) { _ = try await kit() }

    func transcribe(_ audio: AudioSamples, hints: RecognitionHints) async throws(EngineError) -> String {
        let kit = try await kit()
        var hints = hints
        do {
            // Terms only steer Whisper inside a sentence in the spoken language, so auto-detect with a dictionary
            // detects first. That costs one more encoder pass (about 0.4 s), which plain auto-detect skips.
            if hints.language == nil, !hints.vocabulary.isEmpty {
                hints.language = Language(rawValue: try await kit.detectLangauge(audioArray: audio.samples).language)
            }
            var options = Self.decodingOptions(for: audio, hints: hints)
            if let tokenizer = kit.tokenizer, let prompt = hints.prompt {
                if let cached = cachedPrompt, cached.text == prompt {
                    options.promptTokens = cached.tokens
                } else {
                    let tokens = tokenizer.encode(text: prompt).filter { $0 < tokenizer.specialTokens.specialTokenBegin }
                    cachedPrompt = (prompt, tokens)
                    options.promptTokens = tokens
                }
            }
            let results = try await kit.transcribe(audioArray: audio.samples, decodeOptions: options)
            return results.map(\.text).joined(separator: " ")
        } catch {
            throw Task.isCancelled ? .cancelled : .badResponse
        }
    }

    static func decodingOptions(for audio: AudioSamples, hints: RecognitionHints) -> DecodingOptions {
        DecodingOptions(
            language: hints.language?.rawValue,
            temperatureFallbackCount: 2,
            detectLanguage: hints.language == nil,
            skipSpecialTokens: true,
            withoutTimestamps: audio.duration < 28,
            // WhisperKit defaults windowClipTime to 1.0s, skipping the decode loop on trimmed clips <= 1.0s.
            windowClipTime: 0,
            suppressBlank: true,
            chunkingStrategy: audio.duration > 30 ? .vad : nil
        )
    }

    static func mapLoadError(_ error: Error) -> EngineError {
        if error is CancellationError || Task.isCancelled { return .cancelled }
        if let engineError = error as? EngineError { return engineError }
        if let whisperError = error as? WhisperError {
            switch whisperError {
            case .modelsUnavailable, .tokenizerUnavailable:
                return .modelMissing
            default:
                return .rejected("WhisperKit failed to load: \(whisperError.localizedDescription)")
            }
        }
        if let cocoaError = error as? CocoaError,
           cocoaError.code == .fileReadNoSuchFile || cocoaError.code == .fileNoSuchFile {
            return .modelMissing
        }
        return .rejected("WhisperKit failed to load: \(error.localizedDescription)")
    }

    private func kit() async throws(EngineError) -> WhisperKit {
        guard files.isInstalled(.whisper(model)) else { throw .modelMissing }
        let task = loading ?? Task { [model, files] in
            let config = WhisperKitConfig(modelFolder: files.folder(.whisper(model)).path,
                                          tokenizerFolder: files.root, verbose: false, logLevel: .none,
                                          load: true, download: false)
            return Loaded(kit: try await WhisperKit(config))
        }
        loading = task
        do {
            return try await task.value.kit
        } catch {
            loading = nil
            throw Self.mapLoadError(error)
        }
    }

    /// Downloads the model and the tokenizer every large-v3 variant shares.
    static func download(_ model: WhisperModel, into files: ModelFiles, endpoint: String,
                         progress: @escaping @Sendable (Double) -> Void) async throws {
        _ = try await WhisperKit.download(variant: model.rawValue, downloadBase: files.root, endpoint: endpoint) {
            progress($0.fractionCompleted * 0.99)
        }
        _ = try await HubApiWrapper(downloadBase: files.root, endpoint: endpoint)
            .snapshot(from: .init(id: ModelFiles.whisperTokenizer),
                      matching: ["config.json", "tokenizer.json", "tokenizer_config.json"])
    }
}
