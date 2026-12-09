import Foundation

// MARK: - Engine surface

public struct RecognitionHints: Equatable, Sendable {
    /// nil = let the engine detect the language.
    public var language: Language?
    /// Dictionary terms the engine should expect.
    public var vocabulary: [String]
    /// Short trailing text from prior streaming clauses (<= 12 chars) appended to steer continuity.
    public var continuitySuffix: String

    public init(language: Language? = nil, vocabulary: [String] = [], continuitySuffix: String = "") {
        self.language = language
        self.vocabulary = vocabulary
        self.continuitySuffix = ClauseStitcher.continuitySuffix(from: continuitySuffix, maxChars: Self.maxContinuitySuffixCharacters)
    }

    public func withSuffix(_ suffix: String) -> RecognitionHints {
        var copy = self
        copy.continuitySuffix = ClauseStitcher.continuitySuffix(from: suffix, maxChars: Self.maxContinuitySuffixCharacters)
        return copy
    }

    /// What Whisper-style engines read as the conversation so far. They continue its language, script and spelling,
    /// so a plain sentence in the spoken language that uses the terms steers all three: Simplified rather than
    /// Traditional characters, "bug" rather than "Book". A bare word list or a colon-led glossary leaks its
    /// punctuation into the transcript instead.
    /// Bounded safely below Whisper's 224-token prompt window (preserving highest-priority terms first, since
    /// Whisper truncates overflowing prompts from the front).
    private static let maxPromptCharacters = 200
    private static let maxPromptUTF8Bytes = 360
    private static let maxContinuitySuffixCharacters = 12

    public var prompt: String? {
        let prefix: String
        let separator: String
        let lastSeparator: String
        let suffix: String
        let emptyFallback: String?

        switch language?.rawValue {
        case "zh":
            prefix = "我们刚才聊到了 "
            separator = "、"
            lastSeparator = " 和 "
            suffix = "。"
            emptyFallback = "以下是普通话的句子。"
        case "ja":
            prefix = "先ほど "
            separator = "、"
            lastSeparator = " と "
            suffix = " について話しました。"
            emptyFallback = nil
        case "ko":
            prefix = "방금 "
            separator = ", "
            lastSeparator = " 및 "
            suffix = "에 대해 이야기했습니다."
            emptyFallback = nil
        case "es":
            prefix = "Acabamos de hablar sobre "
            separator = ", "
            lastSeparator = " y "
            suffix = "."
            emptyFallback = nil
        case "fr":
            prefix = "Nous venons de parler de "
            separator = ", "
            lastSeparator = " et "
            suffix = "."
            emptyFallback = nil
        case "de":
            prefix = "Wir haben gerade über "
            separator = ", "
            lastSeparator = " und "
            suffix = " gesprochen."
            emptyFallback = nil
        default:
            prefix = "We just talked about "
            separator = ", "
            lastSeparator = " and "
            suffix = "."
            emptyFallback = nil
        }

        let tail = ClauseStitcher.continuitySuffix(from: continuitySuffix, maxChars: Self.maxContinuitySuffixCharacters)
        let reservedChars = tail.isEmpty ? 0 : tail.count + 1
        let reservedUTF8 = tail.isEmpty ? 0 : tail.utf8.count + 1
        let charBudget = max(0, Self.maxPromptCharacters - reservedChars)
        let utf8Budget = max(0, Self.maxPromptUTF8Bytes - reservedUTF8)

        let baseChars = prefix.count + suffix.count
        let baseUTF8 = prefix.utf8.count + suffix.utf8.count
        let sepChars = separator.count
        let sepUTF8 = separator.utf8.count
        let lastSepChars = lastSeparator.count
        let lastSepUTF8 = lastSeparator.utf8.count

        var selected: [Substring] = []
        selected.reserveCapacity(min(vocabulary.count, 32))
        var termsChars = 0
        var termsUTF8 = 0

        for raw in vocabulary {
            let trimmed = Self.trimWhitespace(raw)
            guard !trimmed.isEmpty else { continue }
            let nextCount = selected.count + 1
            let nextTermsChars = termsChars + trimmed.count
            let nextTermsUTF8 = termsUTF8 + trimmed.utf8.count
            let joinChars = nextCount < 2 ? 0 : (nextCount - 2) * sepChars + lastSepChars
            let joinUTF8 = nextCount < 2 ? 0 : (nextCount - 2) * sepUTF8 + lastSepUTF8
            if baseChars + nextTermsChars + joinChars <= charBudget
                && baseUTF8 + nextTermsUTF8 + joinUTF8 <= utf8Budget {
                selected.append(trimmed)
                termsChars = nextTermsChars
                termsUTF8 = nextTermsUTF8
            } else {
                break
            }
        }

        guard !selected.isEmpty else {
            if let fallback = emptyFallback {
                return tail.isEmpty ? fallback : ClauseStitcher.join([fallback, tail])
            }
            return tail.isEmpty ? nil : tail
        }
        var out = ""
        let totalUTF8 = baseUTF8 + termsUTF8 + (selected.count < 2 ? 0 : (selected.count - 2) * sepUTF8 + lastSepUTF8)
        out.reserveCapacity(totalUTF8 + reservedUTF8)
        out += prefix
        for idx in selected.indices {
            if idx > 0 {
                out += (idx == selected.count - 1) ? lastSeparator : separator
            }
            out += selected[idx]
        }
        out += suffix
        return tail.isEmpty ? out : ClauseStitcher.join([out, tail])
    }

    private static func trimWhitespace(_ s: String) -> Substring {
        var start = s.startIndex
        let endLimit = s.endIndex
        while start < endLimit && (s[start].isWhitespace || s[start].isNewline) {
            s.formIndex(after: &start)
        }
        var end = endLimit
        while end > start {
            let prev = s.index(before: end)
            if s[prev].isWhitespace || s[prev].isNewline {
                end = prev
            } else {
                break
            }
        }
        return s[start..<end]
    }
}

/// Speech to text. Adapters own their wire format and map every failure to `EngineError`.
public protocol Transcriber: Sendable {
    func transcribe(_ audio: AudioSamples, hints: RecognitionHints) async throws(EngineError) -> String
}

/// Optional streaming capability for speech engines that consume 16 kHz mono PCM chunks while recording.
public protocol StreamingTranscriber: Transcriber {
    func startSession(hints: RecognitionHints) async throws(EngineError) -> any TranscriptionSession
}

/// One in-flight streaming transcription session. Implementations serialize internal work and map failures to `EngineError`.
public protocol TranscriptionSession: Sendable {
    func feed(_ samples: [Float]) async
    func finish() async throws(EngineError) -> String
    func cancel() async
}

/// One chat completion. Prompts and reply parsing live in Core, so every engine behaves the same.
public protocol ChatModel: Sendable {
    func reply(to prompt: Prompt) async throws(EngineError) -> String
}

/// Optional streaming capability for chat models that emit incremental text deltas as tokens arrive.
public protocol StreamingChatModel: ChatModel {
    func streamReply(to prompt: Prompt, onDelta: @escaping @Sendable (String) -> Void) async throws(EngineError) -> String
}

/// One page a web search returned.
public struct SearchHit: Equatable, Sendable {
    public let title: String
    public let url: String
    public let snippet: String

    public init(title: String, url: String, snippet: String) {
        self.title = title
        self.url = url
        self.snippet = snippet
    }
}

/// Live web search behind the Ask mode's live-information gate. Engines map every failure to `EngineError`;
/// a failed search just means the answer comes without fresh sources.
public protocol SearchEngine: Sendable {
    func search(_ query: String) async throws(EngineError) -> [SearchHit]
}

/// The search that never runs: a pipeline without web search set up. Finding nothing is the same as having no
/// engine, so the callers fall back identically.
public struct NoSearch: SearchEngine {
    public init() {}
    public func search(_ query: String) async throws(EngineError) -> [SearchHit] { [] }
}

public enum EngineError: Error, Equatable, Sendable {
    case offline
    case unauthorized
    case rateLimited
    case serverBusy
    case timedOut
    /// The service refused the request (4xx), with its message: "model not found", "invalid parameter".
    case rejected(String)
    case badResponse
    case modelMissing
    case missingCredential
    /// This Mac or this build can't run the engine (on-device AI without its Metal shaders).
    case unsupported
    case cancelled
}

// MARK: - Results

public enum Output: Equatable, Sendable {
    public enum Silence: Equatable, Sendable {
        /// The engine heard no speech.
        case noSpeech
        /// Only filler, or the speaker cancelled the whole utterance.
        case nothingSaid
    }

    case insert(String)
    case replaceSelection(String)
    case answer(String)
    case open(URL)
    case nothing(Silence)
}

public enum Stage: String, Codable, Equatable, Sendable {
    case preparing, transcribing, polishing, translating, searching, answering
}

public struct PipelineResult: Equatable, Sendable {
    /// What the engine heard, after cleanup and dictionary correction. Kept in History.
    public var transcript: String
    public var output: Output
    public var elapsed: Duration
}

public struct PipelineFailure: Error, Equatable, Sendable {
    public var reason: Failure
    public var stage: Stage
    /// Set once transcription succeeded, so a failed entry still shows (and can copy) the words.
    public var transcript: String?

    public init(reason: Failure, stage: Stage, transcript: String?) {
        self.reason = reason
        self.stage = stage
        self.transcript = transcript
    }
}

/// Everything user-specific one job needs, snapshotted when the job starts.
public struct JobContext: Equatable, Sendable {
    public var language: Language?
    public var profile: String
    public var tone: String?
    public var lexicon: Lexicon
    public var activeContext: ActiveContext?

    public init(language: Language? = nil, profile: String = "", tone: String? = nil, lexicon: Lexicon = Lexicon(),
                activeContext: ActiveContext? = nil) {
        self.language = language
        self.profile = profile
        self.tone = tone
        self.lexicon = lexicon
        self.activeContext = activeContext
    }
}

/// How long the AI step may take before the job fails with a timeout. Not a setting.
public enum Budget {
    public static func ai(local: Bool, audio: Duration, request: Request = .dictate) -> Duration {
        if case .ask = request { return local ? .seconds(60) : .seconds(30) }
        if local { return .seconds(30) }
        return max(.seconds(8), .seconds(6) + audio * 0.3)
    }
}

// MARK: - Pipeline

/// The whole AI path for one job: transcribe → clean up → dictionary → the mode's operation → output.
public struct Pipeline: Sendable {
    public let transcriber: any Transcriber
    public let chat: any ChatModel
    /// The engine whose results Ask answers cite when they need live information. `NoSearch` when web search
    /// is not set up. Kept non-optional: an optional existential field crashed at destroy time on the Command
    /// Line Tools toolchain.
    public let search: any SearchEngine

    public init(transcriber: any Transcriber, chat: any ChatModel, search: any SearchEngine = NoSearch()) {
        self.transcriber = transcriber
        self.chat = chat
        self.search = search
    }

    public func run(_ audio: AudioSamples, _ request: Request, _ context: JobContext, budget: Duration?,
                    stage report: @escaping @Sendable (Stage) -> Void = { _ in })
    async throws(PipelineFailure) -> PipelineResult {
        try await run(audio, request, context, budget: budget, resolveTone: nil, resolveContext: nil,
                      onPartialAnswer: nil, liveSession: nil, stage: report)
    }

    public func run(_ audio: AudioSamples, _ request: Request, _ context: JobContext, budget: Duration?,
                    resolveContext: (@Sendable () async -> ActiveContext?)?,
                    stage report: @escaping @Sendable (Stage) -> Void = { _ in })
    async throws(PipelineFailure) -> PipelineResult {
        try await run(audio, request, context, budget: budget, resolveTone: nil, resolveContext: resolveContext,
                      onPartialAnswer: nil, liveSession: nil, stage: report)
    }

    public func run(_ audio: AudioSamples, _ request: Request, _ context: JobContext, budget: Duration?,
                    resolveTone: (@Sendable () async -> String?)?,
                    resolveContext: (@Sendable () async -> ActiveContext?)? = nil,
                    stage report: @escaping @Sendable (Stage) -> Void = { _ in })
    async throws(PipelineFailure) -> PipelineResult {
        try await run(audio, request, context, budget: budget, resolveTone: resolveTone, resolveContext: resolveContext,
                      onPartialAnswer: nil, liveSession: nil, stage: report)
    }

    public func run(_ audio: AudioSamples, _ request: Request, _ context: JobContext, budget: Duration?,
                    resolveTone: (@Sendable () async -> String?)? = nil,
                    resolveContext: (@Sendable () async -> ActiveContext?)? = nil,
                    onPartialAnswer: (@Sendable (String, String) -> Void)?,
                    stage report: @escaping @Sendable (Stage) -> Void = { _ in })
    async throws(PipelineFailure) -> PipelineResult {
        try await run(audio, request, context, budget: budget, resolveTone: resolveTone, resolveContext: resolveContext,
                      onPartialAnswer: onPartialAnswer, liveSession: nil, stage: report)
    }

    public func run(_ audio: AudioSamples, _ request: Request, _ context: JobContext, budget: Duration?,
                    resolveTone: (@Sendable () async -> String?)? = nil,
                    resolveContext: (@Sendable () async -> ActiveContext?)? = nil,
                    onPartialAnswer: (@Sendable (String, String) -> Void)? = nil,
                    liveSession: (any TranscriptionSession)?,
                    stage report: @escaping @Sendable (Stage) -> Void = { _ in })
    async throws(PipelineFailure) -> PipelineResult {
        let clock = ContinuousClock()
        let start = clock.now

        report(.transcribing)
        let resolvedContext: ActiveContext?
        if let resolveContext {
            resolvedContext = await resolveContext()
        } else {
            resolvedContext = context.activeContext
        }
        let activeContext = resolvedContext?.isEmpty == false ? resolvedContext : nil
        if Task.isCancelled {
            if let liveSession { await liveSession.cancel() }
            throw PipelineFailure(reason: .cancelled, stage: .transcribing, transcript: nil)
        }

        let raw: String
        do {
            if let liveSession {
                raw = try await withTaskCancellationHandler {
                    try await liveSession.finish()
                } onCancel: {
                    Task { await liveSession.cancel() }
                }
            } else {
                let vocabulary = Self.mergedVocabulary(lexicon: context.lexicon.recognitionHints(),
                                                       entities: activeContext?.entities ?? [])
                raw = try await transcriber.transcribe(
                    audio.trimmedSilence(),
                    hints: RecognitionHints(language: context.language, vocabulary: vocabulary))
            }
        } catch let error as EngineError {
            throw PipelineFailure(reason: Failure(error), stage: .transcribing, transcript: nil)
        } catch {
            let reason: Failure = Task.isCancelled ? .cancelled : .badResponse
            throw PipelineFailure(reason: reason, stage: .transcribing, transcript: nil)
        }
        if Task.isCancelled { throw PipelineFailure(reason: .cancelled, stage: .transcribing, transcript: nil) }

        let transcript = context.lexicon.correct(ASRCleanup.strip(raw))
        func result(_ output: Output) -> PipelineResult {
            PipelineResult(transcript: transcript, output: output, elapsed: start.duration(to: clock.now))
        }
        if transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return result(.nothing(.noSpeech)) }
        if Transcript.isFillerOnly(transcript) { return result(.nothing(.nothingSaid)) }

        let resolvedTone: String?
        if let resolveTone {
            resolvedTone = await resolveTone()
        } else {
            resolvedTone = context.tone
        }
        let prompts = PromptContext(spokenLanguage: context.language, profile: context.profile,
                                    tone: resolvedTone, terms: context.lexicon.promptTerms(),
                                    activeContext: activeContext)
        let stage: Stage
        let prompt: Prompt
        let parse: @Sendable (String) -> Output?
        switch request {
        case .dictate:
            stage = .polishing
            prompt = Polish.prompt(transcript, prompts)
            parse = { Self.output(Polish.parse($0, source: transcript)) }
        case let .translate(target):
            stage = .translating
            prompt = Translate.prompt(transcript, to: target, prompts)
            parse = { Self.output(Translate.parse($0, source: transcript)) }
        case let .ask(selection):
            var hits: [SearchHit] = []
            if selection.isEmpty, !(search is NoSearch) {
                // A search that names no site can be answered inline from fresh results. A named site is a
                // request to go there; that stays below, as does the fallback when search finds nothing.
                let query = AskIntent.parse(transcript).flatMap { $0.site == nil ? $0.query : nil }
                    ?? (SearchGate.needsLiveInfo(transcript) ? transcript : nil)
                if let query {
                    report(.searching)
                    hits = await Self.webHits(query, via: search) ?? []
                }
            }
            if selection.isEmpty, hits.isEmpty, let intent = AskIntent.parse(transcript) {
                return result(.open(intent.url))
            }
            stage = .answering
            prompt = Ask.prompt(request: transcript, selection: selection, prompts, results: hits)
            parse = { Ask.parse($0, selection: selection) }
        }

        report(stage)
        // One retry on an empty reply: some cloud models occasionally return nothing for real speech.
        for _ in 0..<2 {
            let onDelta: (@Sendable (String) -> Void)?
            if case let .ask(selection) = request, let onPartialAnswer {
                let filter = LockedAskStreamFilter(selection: selection)
                onDelta = { delta in
                    if let partial = filter.feed(delta) {
                        onPartialAnswer(transcript, partial)
                    }
                }
            } else {
                onDelta = nil
            }
            let reply = await self.reply(to: prompt, budget: budget, onDelta: onDelta)
            if Task.isCancelled { throw PipelineFailure(reason: .cancelled, stage: stage, transcript: transcript) }
            switch reply {
            case nil:
                throw PipelineFailure(reason: .timeout, stage: stage, transcript: transcript)
            case let .failure(error):
                throw PipelineFailure(reason: Failure(error), stage: stage, transcript: transcript)
            case let .success(text):
                if let output = parse(text) { return result(output) }
            }
        }
        throw PipelineFailure(reason: .emptyReply, stage: stage, transcript: transcript)
    }

    /// Merges explicit dictionary hints ahead of transient screen entities, deduplicating case-insensitively.
    public static func mergedVocabulary(lexicon: [String], entities: [String]) -> [String] {
        guard !entities.isEmpty else { return lexicon }
        var seen: Set<String> = []
        seen.reserveCapacity(lexicon.count + entities.count)
        var merged: [String] = []
        merged.reserveCapacity(lexicon.count + entities.count)
        for term in lexicon {
            let key = term.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty else { continue }
            if seen.insert(key).inserted { merged.append(term) }
        }
        for entity in entities {
            let key = entity.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty else { continue }
            if seen.insert(key).inserted { merged.append(entity) }
        }
        return merged
    }

    /// nil = empty reply for real speech (retry).
    private static func output(_ parsed: Parsed) -> Output? {
        switch parsed {
        case let .text(text): .insert(text)
        case .nothingSaid: .nothing(.nothingSaid)
        case .empty: nil
        }
    }

    /// Search hits for an answer, or nil when the engine fails, times out, or finds nothing: the caller then
    /// falls back to opening the results page or answering from the model's own knowledge.
    private static func webHits(_ query: String, via engine: any SearchEngine) async -> [SearchHit]? {
        let operation: @Sendable () async -> [SearchHit]? = {
            do {
                let hits = try await engine.search(query)
                return hits.isEmpty ? nil : hits
            } catch { return nil }
        }
        return await Deadline.race(.seconds(5), operation) ?? nil
    }

    /// nil = the budget ran out first. The losing side is cancelled; engine work that ignores cancellation
    /// (MLX generation) finishes in the background, so the user is never held hostage by it.
    private func reply(to prompt: Prompt, budget: Duration?,
                       onDelta: (@Sendable (String) -> Void)? = nil) async -> Result<String, EngineError>? {
        let chat = self.chat
        let active = ActiveFlag()
        let forward: (@Sendable (String) -> Void)? = if let onDelta {
            { chunk in
                guard active.isActive else { return }
                onDelta(chunk)
            }
        } else {
            nil
        }
        let operation: @Sendable () async -> Result<String, EngineError> = {
            do throws(EngineError) {
                if let streaming = chat as? any StreamingChatModel, let forward {
                    return .success(try await streaming.streamReply(to: prompt, onDelta: forward))
                }
                return .success(try await chat.reply(to: prompt))
            } catch {
                return .failure(error)
            }
        }
        defer { active.deactivate() }
        guard let budget else { return await operation() }
        return await Deadline.race(budget, operation)
    }
}

private final class LockedAskStreamFilter: @unchecked Sendable {
    private let lock = NSLock()
    private var filter: AskStreamFilter

    init(selection: String) {
        self.filter = AskStreamFilter(selection: selection)
    }

    func feed(_ delta: String) -> String? {
        lock.withLock { filter.feed(delta) }
    }
}

private final class ActiveFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true

    var isActive: Bool { lock.withLock { active } }

    func deactivate() {
        lock.withLock { active = false }
    }
}

public enum Deadline {
    /// Returns `operation`'s value, or nil if `budget` passes (or the calling task is cancelled) first.
    public static func race<T: Sendable>(_ budget: Duration, _ operation: @escaping @Sendable () async -> T) async -> T? {
        let gate = RaceGate<T?>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                gate.arm(continuation)
                let work = Task { gate.finish(await operation()) }
                let timer = Task {
                    try? await Task.sleep(for: budget)
                    gate.finish(nil)
                }
                gate.track([work, timer])
            }
        } onCancel: {
            gate.finish(nil)
        }
    }
}

/// Resumes a continuation exactly once, whichever racer finishes first, and cancels the others.
final class RaceGate<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    private var early: T?
    private var finished = false
    private var tasks: [Task<Void, Never>] = []

    func arm(_ continuation: CheckedContinuation<T, Never>) {
        lock.lock()
        if finished, let early {
            lock.unlock()
            continuation.resume(returning: early)
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }

    func track(_ tasks: [Task<Void, Never>]) {
        lock.lock()
        if finished {
            lock.unlock()
            tasks.forEach { $0.cancel() }
        } else {
            self.tasks = tasks
            lock.unlock()
        }
    }

    func finish(_ value: T) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        if continuation == nil { early = value }
        let tasks = self.tasks
        lock.unlock()
        tasks.forEach { $0.cancel() }
        continuation?.resume(returning: value)
    }
}
