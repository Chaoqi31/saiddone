import Foundation
import Testing
@testable import SaidDoneCore

private struct StubTranscriber: Transcriber {
    var result: Result<String, EngineError>
    func transcribe(_ audio: AudioSamples, hints: RecognitionHints) async throws(EngineError) -> String {
        try result.get()
    }
}

/// Replies from a script, one per call; records every prompt.
private final class ScriptedChat: ChatModel, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [Result<String, EngineError>]
    private(set) var prompts: [Prompt] = []
    let delay: Duration

    init(_ replies: [Result<String, EngineError>], delay: Duration = .zero) {
        self.replies = replies
        self.delay = delay
    }

    func reply(to prompt: Prompt) async throws(EngineError) -> String {
        let next: Result<String, EngineError> = lock.withLock {
            prompts.append(prompt)
            return replies.isEmpty ? .success("") : replies.removeFirst()
        }
        if delay > .zero {
            do { try await Task.sleep(for: delay) } catch { throw .cancelled }
        }
        return try next.get()
    }
}

/// Search results from a script; records every query.
private final class ScriptedSearch: SearchEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var results: Result<[SearchHit], EngineError>?
    private(set) var queries: [String] = []

    init(_ results: Result<[SearchHit], EngineError>?) { self.results = results }

    func search(_ query: String) async throws(EngineError) -> [SearchHit] {
        lock.withLock { queries.append(query) }
        guard let results else { return [] }
        return try results.get()
    }
}

private let speech = AudioSamples(samples: [Float](repeating: 0.2, count: 16_000))

private func run(heard: String, replies: [Result<String, EngineError>], _ request: Request = .dictate,
                 context: JobContext = JobContext(), budget: Duration? = nil,
                 search: any SearchEngine = NoSearch()) async
-> (Result<PipelineResult, PipelineFailure>, ScriptedChat) {
    let chat = ScriptedChat(replies)
    let pipeline = Pipeline(transcriber: StubTranscriber(result: .success(heard)), chat: chat, search: search)
    do throws(PipelineFailure) {
        return (.success(try await pipeline.run(speech, request, context, budget: budget)), chat)
    } catch {
        return (.failure(error), chat)
    }
}

struct PipelineTests {
    @Test func dictationCorrectsTermsBeforeThePromptAndInsertsTheReply() async throws {
        var lexicon = Lexicon()
        lexicon.add("Vercel", misheard: ["Verso"], at: .now)
        let (result, chat) = await run(heard: "deploy it on Verso", replies: [.success("Deploy it on Vercel.")],
                                       context: JobContext(lexicon: lexicon))
        let value = try result.get()
        #expect(value.transcript == "deploy it on Vercel")
        #expect(value.output == .insert("Deploy it on Vercel."))
        #expect(chat.prompts.first?.user.contains("deploy it on Vercel") == true)
        #expect(chat.prompts.first?.system.contains("【术语表】") == true)
    }

    @Test func blankAndFillerTranscriptsNeverReachTheModel() async throws {
        let (blank, chat1) = await run(heard: "  ", replies: [])
        #expect(try blank.get().output == .nothing(.noSpeech))
        let (filler, chat2) = await run(heard: "嗯 那个 就是 呃", replies: [])
        #expect(try filler.get().output == .nothing(.nothingSaid))
        #expect(chat1.prompts.isEmpty && chat2.prompts.isEmpty)
    }

    @Test func emptyReplyIsRetriedOnceThenFailsKeepingTheTranscript() async throws {
        let (retried, chat) = await run(heard: "send the report", replies: [.success(""), .success("Send the report.")])
        #expect(try retried.get().output == .insert("Send the report."))
        #expect(chat.prompts.count == 2)

        let (failed, _) = await run(heard: "send the report", replies: [.success(""), .success("（空文本）")])
        #expect(failed == .failure(PipelineFailure(reason: .emptyReply, stage: .polishing, transcript: "send the report")))
    }

    @Test func emptyReplyForASpokenCancelIsNothingSaid() async throws {
        let (result, chat) = await run(heard: "给小王发消息说明天开会 算了", replies: [.success("")])
        #expect(try result.get().output == .nothing(.nothingSaid))
        #expect(chat.prompts.count == 1)
    }

    @Test func realContentBeforeACancelWordIsKept() async throws {
        let (result, _) = await run(heard: "给小王发消息说明天开会 算了", replies: [.success("给小王发消息，说明天开会。")])
        #expect(try result.get().output == .insert("给小王发消息，说明天开会。"))
    }

    @Test func engineErrorsKeepTheirStage() async {
        let pipeline = Pipeline(transcriber: StubTranscriber(result: .failure(.offline)), chat: ScriptedChat([]))
        do throws(PipelineFailure) {
            _ = try await pipeline.run(speech, .dictate, JobContext(), budget: nil)
            Issue.record("expected a failure")
        } catch {
            #expect(error == PipelineFailure(reason: .offline, stage: .transcribing, transcript: nil))
        }
        let (result, _) = await run(heard: "hello", replies: [.failure(.rejected("model not found"))],
                                    .translate(to: .english))
        #expect(result == .failure(PipelineFailure(reason: .rejected("model not found"), stage: .translating,
                                                   transcript: "hello")))
    }

    @Test func slowModelTimesOutAtTheBudget() async {
        let chat = ScriptedChat([.success("late")], delay: .seconds(5))
        let pipeline = Pipeline(transcriber: StubTranscriber(result: .success("hello there")), chat: chat)
        let clock = ContinuousClock()
        let start = clock.now
        do throws(PipelineFailure) {
            _ = try await pipeline.run(speech, .dictate, JobContext(), budget: .milliseconds(100))
            Issue.record("expected a timeout")
        } catch {
            #expect(error.reason == .timeout)
            #expect(error.transcript == "hello there")
        }
        #expect(start.duration(to: clock.now) < .seconds(2))
    }

    @Test func cancellingTheJobEndsItPromptly() async {
        let chat = ScriptedChat([.success("late")], delay: .seconds(5))
        let pipeline = Pipeline(transcriber: StubTranscriber(result: .success("hello there")), chat: chat)
        let (stages, continuation) = AsyncStream<Stage>.makeStream()
        let task = Task { () async throws(PipelineFailure) -> PipelineResult in
            try await pipeline.run(speech, .dictate, JobContext(), budget: .seconds(30)) { stage in
                continuation.yield(stage)
            }
        }
        for await stage in stages where stage == .polishing { break }
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("expected a cancellation")
        } catch {
            #expect(error as? PipelineFailure == PipelineFailure(reason: .cancelled, stage: .polishing,
                                                                 transcript: "hello there"))
        }
    }

    @Test func askWithoutSelectionOpensSpokenSearches() async throws {
        let (result, chat) = await run(heard: "search swift actors on YouTube", replies: [], .ask(selection: ""))
        #expect(try result.get().output == .open(URL(string: "https://www.youtube.com/results?search_query=swift%20actors")!))
        #expect(chat.prompts.isEmpty)
    }

    @Test func anUnnamedSearchIsAnsweredInlineFromRealResults() async throws {
        let hits = [SearchHit(title: "Swift 6.2 released", url: "https://swift.org/blog/", snippet: "Swift 6.2 is out.")]
        let (result, chat) = await run(heard: "搜一下 swift 最新版本", replies: [.success("ANSWER:\nSwift 6.2。\n\nSources:\n[Swift 6.2 released](https://swift.org/blog/)")],
                                       .ask(selection: ""), search: ScriptedSearch(.success(hits)))
        #expect(try result.get().output == .answer("Swift 6.2。\n\nSources:\n[Swift 6.2 released](https://swift.org/blog/)"))
        #expect(chat.prompts.first?.user.contains("<search_results>") == true)
    }

    @Test func aNamedSiteStillOpensEvenWithSearchSetUp() async throws {
        let search = ScriptedSearch(.success([SearchHit(title: "t", url: "https://x.example", snippet: "s")]))
        let (result, chat) = await run(heard: "在B站搜索 SwiftUI 教程", replies: [], .ask(selection: ""), search: search)
        #expect(try result.get().output == .open(URL(string: "https://search.bilibili.com/all?keyword=SwiftUI%20%E6%95%99%E7%A8%8B")!))
        #expect(chat.prompts.isEmpty && search.queries.isEmpty)
    }

    @Test func searchFailureFallsBackToOpeningTheResultsPage() async throws {
        let (result, chat) = await run(heard: "搜一下 苹果发布会", replies: [], .ask(selection: ""),
                                       search: ScriptedSearch(.failure(.offline)))
        #expect(try result.get().output == .open(URL(string: "https://www.google.com/search?q=%E8%8B%B9%E6%9E%9C%E5%8F%91%E5%B8%83%E4%BC%9A")!))
        #expect(chat.prompts.isEmpty)
    }

    @Test func aLiveQuestionWithoutASpokenSearchIsAugmentedToo() async throws {
        let hits = [SearchHit(title: "Weather", url: "https://weather.example", snippet: "Sunny, 22C today.")]
        let (result, chat) = await run(heard: "今天上海天气怎么样", replies: [.success("ANSWER:\n晴，22 度。")],
                                       .ask(selection: ""), search: ScriptedSearch(.success(hits)))
        #expect(try result.get().output == .answer("晴，22 度。"))
        #expect(chat.prompts.first?.user.contains("weather.example") == true)
    }

    @Test func aTimelessQuestionSearchesNothing() async throws {
        let search = ScriptedSearch(nil)
        let (result, chat) = await run(heard: "什么是冒泡排序", replies: [.success("ANSWER:\n一种排序算法。")],
                                       .ask(selection: ""), search: search)
        #expect(try result.get().output == .answer("一种排序算法。"))
        #expect(search.queries.isEmpty)
        #expect(chat.prompts.first?.user.contains("<search_results>") != true)
    }

    @Test func askEditsTheSelectionOnlyWhenTheModelSaysEdit() async throws {
        let (edit, _) = await run(heard: "make it shorter", replies: [.success("EDIT:\nShort.")],
                                  .ask(selection: "A long sentence."))
        #expect(try edit.get().output == .replaceSelection("Short."))
        let (answer, _) = await run(heard: "what does this mean", replies: [.success("It means X.")],
                                    .ask(selection: "A long sentence."))
        #expect(try answer.get().output == .answer("It means X."))
    }

    @Test func shortRealRepliesAndPoliteThanksAreNotSwallowed() async throws {
        for phrase in ["好", "好啊", "那就好啊", "谢谢", "Thank you."] {
            let (result, chat) = await run(heard: phrase, replies: [.success(phrase)])
            #expect(try result.get().output == .insert(phrase))
            #expect(chat.prompts.count == 1)
        }
    }

    @Test func noSearchNeverReportsSearchingStage() async throws {
        let stages = StageRecorder()
        let pipeline = Pipeline(transcriber: StubTranscriber(result: .success("今天上海天气怎么样")),
                                chat: ScriptedChat([.success("ANSWER:\n晴。")] ),
                                search: NoSearch())
        let result = try await pipeline.run(speech, .ask(selection: ""), JobContext(), budget: nil) {
            stages.append($0)
        }
        #expect(result.output == .answer("晴。"))
        #expect(!stages.values.contains(.searching))
        #expect(stages.values == [.transcribing, .answering])

        let withSearchStages = StageRecorder()
        let withSearch = Pipeline(transcriber: StubTranscriber(result: .success("今天上海天气怎么样")),
                                  chat: ScriptedChat([.success("ANSWER:\n晴。")] ),
                                  search: ScriptedSearch(.success([])))
        _ = try await withSearch.run(speech, .ask(selection: ""), JobContext(), budget: nil) {
            withSearchStages.append($0)
        }
        #expect(withSearchStages.values == [.transcribing, .searching, .answering])
    }

    @Test func budgetScalesWithAudioForCloudOnlyAndExtendsForAsk() {
        #expect(Budget.ai(local: true, audio: .seconds(60)) == .seconds(30))
        #expect(Budget.ai(local: false, audio: .seconds(1)) == .seconds(8))
        #expect(Budget.ai(local: false, audio: .seconds(60)) == .seconds(24))
        #expect(Budget.ai(local: false, audio: .seconds(60), request: .translate(to: .english)) == .seconds(24))
        #expect(Budget.ai(local: true, audio: .seconds(2), request: .ask(selection: "")) == .seconds(60))
        #expect(Budget.ai(local: false, audio: .seconds(2), request: .ask(selection: "hi")) == .seconds(30))
    }

    @Test func deferredToneResolvesAfterTranscriptionAndInjectsIntoPrompt() async throws {
        let chat = ScriptedChat([.success("Done.")])
        let pipeline = Pipeline(transcriber: StubTranscriber(result: .success("ship it")), chat: chat)
        let result = try await pipeline.run(speech, .dictate, JobContext(), budget: nil,
                                            resolveTone: { "Formal engineering tone" })
        #expect(result.output == .insert("Done."))
        #expect(chat.prompts.first?.system.contains("Formal engineering tone") == true)
    }

    @Test func askStreamFilterStripsHeadersHandlesChunkBoundariesAndSuppressesEdits() {
        // 1. ANSWER: split across chunks, leading whitespace stripped, raw header never emitted.
        var answerFilter = AskStreamFilter(selection: "")
        var emitted: [String] = []
        for chunk in ["  \n", "ANS", "WER:", "\n", "Hello", " ", "world"] {
            if let text = answerFilter.feed(chunk) { emitted.append(text) }
        }
        #expect(emitted == ["Hello", "Hello ", "Hello world"])
        #expect(emitted.allSatisfy { !$0.contains("ANSWER:") })

        // 2. EDIT: with non-empty selection is completely suppressed.
        var editFilter = AskStreamFilter(selection: "old text")
        var editEmitted: [String] = []
        for chunk in ["ED", "IT:", "\n", "Rewritten", " text"] {
            if let text = editFilter.feed(chunk) { editEmitted.append(text) }
        }
        #expect(editEmitted.isEmpty)

        // 3. EDIT: with empty selection strips EDIT: and streams body (matching Ask.parse).
        var emptySelEdit = AskStreamFilter(selection: "")
        var emptySelEmitted: [String] = []
        for chunk in ["ED", "IT:\n", "Direct answer"] {
            if let text = emptySelEdit.feed(chunk) { emptySelEmitted.append(text) }
        }
        #expect(emptySelEmitted == ["Direct answer"])

        // 4. Ambiguous prefix "ANSWER" (6 chars) buffers until 7th char diverges ("S"), then emits full prose.
        var proseFilter = AskStreamFilter(selection: "")
        #expect(proseFilter.feed("ANS") == nil)
        #expect(proseFilter.feed("WER") == nil)
        #expect(proseFilter.feed("S are clear.") == "ANSWERS are clear.")

        // 5. Model omits header completely -> emits prose directly.
        var directFilter = AskStreamFilter(selection: "")
        #expect(directFilter.feed("Swift ") == "Swift ")
        #expect(directFilter.feed("6.2") == "Swift 6.2")

        // 6. Non-empty selection with ANSWER: still streams the answer body cleanly.
        var selAnswerFilter = AskStreamFilter(selection: "let x = 1")
        #expect(selAnswerFilter.feed("ANSWER:\nIt declares ") == "It declares ")
        #expect(selAnswerFilter.feed("a constant.") == "It declares a constant.")

        // 7. Leading <think> block is held until </think> closes, then ANSWER: is stripped.
        var thinkFilter = AskStreamFilter(selection: "")
        #expect(thinkFilter.feed("<thi") == nil)
        #expect(thinkFilter.feed("nk>secret reasoning") == nil)
        #expect(thinkFilter.feed("</think>\nANS") == nil)
        #expect(thinkFilter.feed("WER:\nVisible") == "Visible")
    }

    @Test func streamingAskPipelineEmitsCleanPartialsAndSuppressesEditStreaming() async throws {
        // 1. Pure Ask streams cleaned partial answers and finishes with .answer.
        let streamingChat = ScriptedStreamingChat(chunks: ["ANS", "WER:\n", "Swift ", "is fast."])
        let pipeline = Pipeline(transcriber: StubTranscriber(result: .success("what is swift")), chat: streamingChat)
        let partials = PartialRecorder()
        let result = try await pipeline.run(speech, .ask(selection: ""), JobContext(), budget: .seconds(5),
                                            onPartialAnswer: { q, body in partials.append((q, body)) })
        #expect(result.output == .answer("Swift is fast."))
        #expect(partials.values.map(\.0) == ["what is swift", "what is swift"])
        #expect(partials.values.map(\.1) == ["Swift ", "Swift is fast."])

        // 2. Ask with selection and EDIT: emits zero partials and returns .replaceSelection.
        let editChat = ScriptedStreamingChat(chunks: ["ED", "IT:\n", "Shorter."])
        let editPipeline = Pipeline(transcriber: StubTranscriber(result: .success("shorten it")), chat: editChat)
        let editPartials = PartialRecorder()
        let editResult = try await editPipeline.run(speech, .ask(selection: "A very long sentence."), JobContext(),
                                                    budget: .seconds(5),
                                                    onPartialAnswer: { q, body in editPartials.append((q, body)) })
        #expect(editResult.output == .replaceSelection("Shorter."))
        #expect(editPartials.values.isEmpty)

        // 3. Dictate does not emit partial answers even if onPartialAnswer is provided.
        let dictateChat = ScriptedStreamingChat(chunks: ["Clean ", "text."])
        let dictatePipeline = Pipeline(transcriber: StubTranscriber(result: .success("um clean text")), chat: dictateChat)
        let dictatePartials = PartialRecorder()
        let dictateResult = try await dictatePipeline.run(speech, .dictate, JobContext(), budget: .seconds(5),
                                                          onPartialAnswer: { q, body in dictatePartials.append((q, body)) })
        #expect(dictateResult.output == .insert("Clean text."))
        #expect(dictatePartials.values.isEmpty)
    }
}

private final class ScriptedStreamingChat: StreamingChatModel, @unchecked Sendable {
    let chunks: [String]
    let chunkDelay: Duration

    init(chunks: [String], chunkDelay: Duration = .zero) {
        self.chunks = chunks
        self.chunkDelay = chunkDelay
    }

    func reply(to prompt: Prompt) async throws(EngineError) -> String {
        try await streamReply(to: prompt, onDelta: { _ in })
    }

    func streamReply(to prompt: Prompt, onDelta: @escaping @Sendable (String) -> Void) async throws(EngineError) -> String {
        var full = ""
        for chunk in chunks {
            if chunkDelay > .zero {
                do { try await Task.sleep(for: chunkDelay) } catch { throw .cancelled }
            }
            if Task.isCancelled { throw .cancelled }
            full += chunk
            onDelta(chunk)
        }
        return full
    }
}

private final class PartialRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(String, String)] = []
    func append(_ pair: (String, String)) { lock.withLock { items.append(pair) } }
    var values: [(String, String)] { lock.withLock { items } }
}

private final class StageRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Stage] = []
    func append(_ stage: Stage) { lock.withLock { items.append(stage) } }
    var values: [Stage] { lock.withLock { items } }
}

/// Random engine behaviors through the real pipeline: every job must terminate, a success always carries the
/// words heard and a non-empty output, a failure keeps the transcript it already had, and an empty AI reply is
/// never presented as success. Seeded, so a failure replays.
struct PipelinePropertyTests {
    private struct LCG: RandomNumberGenerator {
        var state: UInt64
        init(seed: UInt64) { state = seed &* 6364136223846793005 &+ 1442695040888963407 }
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state
        }
    }

    @Test(arguments: Array(0..<20))
    func randomEngineBehaviorAlwaysEndsSomewhereSound(seed: UInt64) async {
        var rng = LCG(seed: seed &+ 1)
        let replies: [Result<String, EngineError>] = [
            .success("Done, shipped."), .success(""), .failure(.offline), .failure(.timedOut),
            .failure(.unauthorized), .failure(.badResponse),
        ]
        let searches: [Result<[SearchHit], EngineError>?] = [nil, .success([SearchHit(title: "Swift 6.2", url: "https://swift.org", snippet: "released today")]), .failure(.offline)]

        for job in 0..<15 {
            let request: Request = switch rng.next() % 3 {
            case 0: .dictate
            case 1: .translate(to: .english)
            default: .ask(selection: rng.next() % 2 == 0 ? "selected words" : "")
            }
            var chosen: [Result<String, EngineError>] = []
            for _ in 0..<(Int(rng.next() % 3) + 1) { chosen.append(replies[Int(rng.next() % 6)]) }
            let search = ScriptedSearch(searches[Int(rng.next() % 3)])

            let (result, _) = await run(heard: "ship it on friday", replies: chosen, request, search: search)
            switch result {
            case let .success(value):
                let outputText: String? = switch value.output {
                case let .insert(text): text
                case let .replaceSelection(text): text
                case let .answer(text): text
                case .open: "url"
                case .nothing: nil
                }
                if value.transcript != "ship it on friday" || (outputText ?? "").isEmpty {
                    #expect(Bool(false), "seed \(seed) job \(job): success carried \(value)")
                    return
                }
            case let .failure(failure):
                let transcriptSound = failure.transcript == nil || failure.transcript == "ship it on friday"
                if !transcriptSound {
                    #expect(Bool(false), "seed \(seed) job \(job): failure transcript \(failure.transcript ?? "nil")")
                    return
                }
            }
        }
        #expect(Bool(true))
    }
}
