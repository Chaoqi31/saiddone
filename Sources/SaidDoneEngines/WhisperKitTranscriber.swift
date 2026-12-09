import Foundation
import SaidDoneCore
@preconcurrency import WhisperKit

/// On-device speech via WhisperKit (Core ML). Loads once, however many callers ask at the same time.
actor WhisperKitTranscriber: StreamingTranscriber, LocalEngine {
    private let model: WhisperModel
    private let files: ModelFiles
    private var loading: Task<Loaded, any Error>?
    private var cachedPrompt: (text: String, tokens: [Int])?
    private var decodeBusy = false
    private var decodeWaiters: [CheckedContinuation<Void, Never>] = []

    /// WhisperKit is not Sendable; the instance never leaves this actor.
    private struct Loaded: @unchecked Sendable { let kit: WhisperKit }

    init(model: WhisperModel, files: ModelFiles) {
        self.model = model
        self.files = files
    }

    func load() async throws(EngineError) { _ = try await kit() }

    func startSession(hints: RecognitionHints) async throws(EngineError) -> any TranscriptionSession {
        _ = try await kit()
        return WhisperStreamingSession(transcriber: self, hints: hints)
    }

    func transcribe(_ audio: AudioSamples, hints: RecognitionHints) async throws(EngineError) -> String {
        let kit = try await kit()
        await acquireDecodeSlot()
        defer { releaseDecodeSlot() }
        if Task.isCancelled { throw .cancelled }
        var hints = hints
        do {
            // Terms only steer Whisper inside a sentence in the spoken language, so auto-detect with a dictionary
            // detects first. That costs one more encoder pass (about 0.4 s), which plain auto-detect skips.
            if hints.language == nil, !hints.vocabulary.isEmpty {
                hints.language = Language(rawValue: try await kit.detectLangauge(audioArray: audio.samples).language)
            }
            var options = Self.decodingOptions(for: audio, hints: hints)
            applyPromptTokens(hints: hints, kit: kit, to: &options)
            let results = try await kit.transcribe(audioArray: audio.samples, decodeOptions: options)
            return results.map(\.text).joined(separator: " ")
        } catch {
            throw Task.isCancelled ? .cancelled : .badResponse
        }
    }

    func detectLanguage(audio: [Float]) async throws(EngineError) -> Language? {
        let kit = try await kit()
        await acquireDecodeSlot()
        defer { releaseDecodeSlot() }
        if Task.isCancelled { throw .cancelled }
        do {
            let detected = try await kit.detectLangauge(audioArray: audio).language
            return detected.isEmpty ? nil : Language(rawValue: detected)
        } catch {
            throw Task.isCancelled ? .cancelled : .badResponse
        }
    }

    func decodeStreamingSlice(
        _ samples: [Float],
        hints: RecognitionHints
    ) async throws(EngineError) -> (text: String, language: Language?) {
        let kit = try await kit()
        await acquireDecodeSlot()
        defer { releaseDecodeSlot() }
        if Task.isCancelled { throw .cancelled }
        do {
            var options = Self.streamingDecodingOptions(hints: hints)
            applyPromptTokens(hints: hints, kit: kit, to: &options)
            let results = try await kit.transcribe(audioArray: samples, decodeOptions: options)
            let text = results.map(\.text).joined(separator: " ")
            let detected = results.first.flatMap { $0.language.isEmpty ? nil : Language(rawValue: $0.language) }
            return (text, detected)
        } catch {
            throw Task.isCancelled ? .cancelled : .badResponse
        }
    }

    private func applyPromptTokens(hints: RecognitionHints, kit: WhisperKit, to options: inout DecodingOptions) {
        guard let tokenizer = kit.tokenizer, let prompt = hints.prompt else { return }
        if let cached = cachedPrompt, cached.text == prompt {
            options.promptTokens = cached.tokens
        } else {
            let tokens = tokenizer.encode(text: prompt).filter { $0 < tokenizer.specialTokens.specialTokenBegin }
            cachedPrompt = (prompt, tokens)
            options.promptTokens = tokens
        }
    }

    private func acquireDecodeSlot() async {
        if !decodeBusy {
            decodeBusy = true
            return
        }
        await withCheckedContinuation { continuation in
            decodeWaiters.append(continuation)
        }
    }

    private func releaseDecodeSlot() {
        if !decodeWaiters.isEmpty {
            let next = decodeWaiters.removeFirst()
            next.resume()
        } else {
            decodeBusy = false
        }
    }

    static func streamingDecodingOptions(hints: RecognitionHints) -> DecodingOptions {
        DecodingOptions(
            language: hints.language?.rawValue,
            temperatureFallbackCount: 2,
            detectLanguage: hints.language == nil,
            skipSpecialTokens: true,
            withoutTimestamps: true,
            windowClipTime: 0,
            suppressBlank: true,
            chunkingStrategy: nil
        )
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

actor WhisperStreamingSession: TranscriptionSession {
    private enum WorkItem: Sendable {
        case detectLanguage([Float])
        case decodeClause([Float])
        case decodeTail([Float], needsLanguageDetect: Bool)
    }

    private let baseHints: RecognitionHints
    private var vad = ClauseVAD()
    private let workContinuation: AsyncStream<WorkItem>.Continuation
    private let workerTask: Task<String, any Error>
    private var queuedEarlyLanguageDetect = false
    private var isClosed = false
    private var isCancelled = false

    init(transcriber: WhisperKitTranscriber, hints: RecognitionHints) {
        self.baseHints = hints
        let (stream, continuation) = AsyncStream.makeStream(of: WorkItem.self)
        self.workContinuation = continuation
        self.workerTask = Task {
            var resolvedLanguage = hints.language
            var clauses: [String] = []
            var stitched = ""

            for await item in stream {
                if Task.isCancelled { throw EngineError.cancelled }
                switch item {
                case let .detectLanguage(audio):
                    guard resolvedLanguage == nil else { continue }
                    if let detected = try? await transcriber.detectLanguage(audio: audio) {
                        resolvedLanguage = detected
                    }
                    if Task.isCancelled { throw EngineError.cancelled }

                case let .decodeClause(slice):
                    var clauseHints = hints
                    clauseHints.language = resolvedLanguage
                    if !stitched.isEmpty {
                        clauseHints = clauseHints.withSuffix(
                            ClauseStitcher.continuitySuffix(from: stitched, maxChars: 12)
                        )
                    }
                    let decoded = try await transcriber.decodeStreamingSlice(slice, hints: clauseHints)
                    if resolvedLanguage == nil, let detected = decoded.language {
                        resolvedLanguage = detected
                    }
                    let trimmed = decoded.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        clauses.append(trimmed)
                        stitched = ClauseStitcher.join(clauses)
                    }

                case let .decodeTail(tail, needsLanguageDetect):
                    if needsLanguageDetect, resolvedLanguage == nil {
                        if let detected = try? await transcriber.detectLanguage(audio: tail) {
                            resolvedLanguage = detected
                        }
                        if Task.isCancelled { throw EngineError.cancelled }
                    }
                    var tailHints = hints
                    tailHints.language = resolvedLanguage
                    if !stitched.isEmpty {
                        tailHints = tailHints.withSuffix(
                            ClauseStitcher.continuitySuffix(from: stitched, maxChars: 12)
                        )
                    }
                    let decoded = try await transcriber.decodeStreamingSlice(tail, hints: tailHints)
                    let trimmed = decoded.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        clauses.append(trimmed)
                        stitched = ClauseStitcher.join(clauses)
                    }
                }
            }

            if Task.isCancelled { throw EngineError.cancelled }
            return stitched
        }
    }

    func feed(_ samples: [Float]) async {
        guard !isClosed, !isCancelled, !samples.isEmpty else { return }
        let update = vad.append(samples)
        if baseHints.language == nil,
           !baseHints.vocabulary.isEmpty,
           !queuedEarlyLanguageDetect,
           let earlyAudio = update.earlyLanguageAudio {
            queuedEarlyLanguageDetect = true
            workContinuation.yield(.detectLanguage(earlyAudio))
        }
        for clause in update.clauses {
            workContinuation.yield(.decodeClause(clause))
        }
    }

    func finish() async throws(EngineError) -> String {
        if isCancelled || Task.isCancelled {
            await cancel()
            throw .cancelled
        }
        if !isClosed {
            isClosed = true
            if let tail = vad.finishTail() {
                let needsDetect = baseHints.language == nil && !baseHints.vocabulary.isEmpty && !queuedEarlyLanguageDetect
                workContinuation.yield(.decodeTail(tail, needsLanguageDetect: needsDetect))
            }
            workContinuation.finish()
        }
        do {
            return try await withTaskCancellationHandler {
                try await workerTask.value
            } onCancel: {
                Task { await self.cancel() }
            }
        } catch let error as EngineError {
            throw error
        } catch {
            throw Task.isCancelled || isCancelled ? .cancelled : .badResponse
        }
    }

    func cancel() async {
        isCancelled = true
        isClosed = true
        workContinuation.finish()
        workerTask.cancel()
        vad.reset()
    }
}
