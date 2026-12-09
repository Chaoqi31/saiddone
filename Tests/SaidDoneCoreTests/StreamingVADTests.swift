import Foundation
import os
import Testing
@testable import SaidDoneCore

struct StreamingVADTests {
    private static let rate = ClauseVAD.sampleRate

    private static func silence(seconds: Double, noiseAmp: Float = 0.0005) -> [Float] {
        let count = Int(seconds * Double(rate))
        guard noiseAmp > 0 else { return [Float](repeating: 0, count: count) }
        return (0..<count).map { i in
            noiseAmp * sinf(Float(i) * 2 * .pi * 60 / Float(rate))
        }
    }

    private static func speech(seconds: Double, amplitude: Float = 0.25, freq: Float = 240) -> [Float] {
        let count = Int(seconds * Double(rate))
        return (0..<count).map { i in
            amplitude * sinf(Float(i) * 2 * .pi * freq / Float(rate))
        }
    }

    private static func feedChunked(_ vad: inout ClauseVAD, audio: [Float], chunkSamples: Int = 640) -> (clauses: [[Float]], earlyCount: Int, earlyAudio: [Float]?) {
        var clauses: [[Float]] = []
        var earlyCount = 0
        var earlyAudio: [Float]?
        var offset = 0
        while offset < audio.count {
            let end = min(audio.count, offset + chunkSamples)
            let update = vad.append(Array(audio[offset..<end]))
            clauses.append(contentsOf: update.clauses)
            if let early = update.earlyLanguageAudio {
                earlyCount += 1
                earlyAudio = early
            }
            offset = end
        }
        return (clauses, earlyCount, earlyAudio)
    }

    @Test func shortPauseOnlyClosesAfterFourPointFiveSeconds() {
        var vad = ClauseVAD()
        let shortLead = Self.silence(seconds: 0.3)
            + Self.speech(seconds: 3.0)
            + Self.silence(seconds: 0.27)
            + Self.speech(seconds: 1.0)
        let first = Self.feedChunked(&vad, audio: shortLead)
        #expect(first.clauses.isEmpty, "270ms pause before 4.5s must not prematurely split")

        let trigger = Self.speech(seconds: 0.8) + Self.silence(seconds: 0.30)
        let second = Self.feedChunked(&vad, audio: trigger)
        #expect(second.clauses.count == 1)
        let clauseDuration = Double(second.clauses[0].count) / Double(Self.rate)
        #expect(clauseDuration >= 4.5 && clauseDuration <= 5.5)
    }

    @Test func longPauseClosesAfterTwoSecondsButNotBefore() {
        var vad = ClauseVAD()
        let tooShort = Self.silence(seconds: 0.3)
            + Self.speech(seconds: 1.0)
            + Self.silence(seconds: 0.60)
        #expect(Self.feedChunked(&vad, audio: tooShort).clauses.isEmpty)

        var vad2 = ClauseVAD()
        let longEnough = Self.silence(seconds: 0.3)
            + Self.speech(seconds: 2.2)
            + Self.silence(seconds: 0.57)
        let out = Self.feedChunked(&vad2, audio: longEnough)
        #expect(out.clauses.count == 1)
        let clauseDuration = Double(out.clauses[0].count) / Double(Self.rate)
        #expect(clauseDuration >= 2.2 && clauseDuration <= 2.8)
    }

    @Test func forcedSplitAtTwelveSecondsCutsAtLowestEnergyInLastThreeSeconds() {
        var vad = ClauseVAD()
        let audio = Self.silence(seconds: 0.3)
            + Self.speech(seconds: 10.2, amplitude: 0.25)
            + Self.speech(seconds: 0.15, amplitude: 0.025)
            + Self.speech(seconds: 2.2, amplitude: 0.25)
        let result = Self.feedChunked(&vad, audio: audio)
        #expect(result.clauses.count == 1, "continuous 12s+ speech must trigger a forced split")
        let firstClauseSec = Double(result.clauses[0].count) / Double(Self.rate)
        #expect(firstClauseSec >= 9.5 && firstClauseSec <= 10.9,
                "forced split should cut near the low-energy dip around 10.2s, got \(firstClauseSec)s")

        let tail = vad.finishTail()
        #expect(tail != nil)
        let tailSec = Double(tail?.count ?? 0) / Double(Self.rate)
        #expect(tailSec >= 1.5 && tailSec <= 2.6, "post-cut speech must remain available for tail decode")
    }

    @Test func earlyLanguageLockIgnoresLeadingSilenceAndFiresOnceAfterTwoSecondsVoiced() {
        var vad = ClauseVAD()
        let lead = Self.feedChunked(&vad, audio: Self.silence(seconds: 4.0, noiseAmp: 0.002))
        #expect(lead.earlyCount == 0)
        #expect(lead.earlyAudio == nil)

        let partial = Self.feedChunked(&vad, audio: Self.speech(seconds: 1.5))
        #expect(partial.earlyCount == 0)

        let crossed = Self.feedChunked(&vad, audio: Self.speech(seconds: 1.0))
        #expect(crossed.earlyCount == 1)
        let earlySec = Double(crossed.earlyAudio?.count ?? 0) / Double(Self.rate)
        #expect(earlySec >= 1.9 && earlySec <= 2.5, "early language audio must exclude the 4s leading silence")

        let more = Self.feedChunked(&vad, audio: Self.speech(seconds: 3.0))
        #expect(more.earlyCount == 0)
    }

    @Test func finishTailPreservesShortClipsAndRejectsTrailingClicksOrNoise() {
        var shortVad = ClauseVAD()
        let shortClip = Self.silence(seconds: 0.5) + Self.speech(seconds: 1.4) + Self.silence(seconds: 0.4)
        let shortUpdate = Self.feedChunked(&shortVad, audio: shortClip)
        #expect(shortUpdate.clauses.isEmpty)
        let shortTail = shortVad.finishTail()
        let expectedBatch = AudioSamples(samples: shortClip, sampleRate: Double(Self.rate)).trimmedSilence().samples
        #expect(shortTail == expectedBatch)
        #expect(shortVad.finishTail() == nil, "finishTail must be idempotent")

        var silentVad = ClauseVAD()
        _ = Self.feedChunked(&silentVad, audio: Self.silence(seconds: 1.0, noiseAmp: 0))
        #expect(silentVad.finishTail() == nil)

        var clickVad = ClauseVAD()
        let withClick = Self.silence(seconds: 0.3)
            + Self.speech(seconds: 2.3)
            + Self.silence(seconds: 0.65)
            + Self.speech(seconds: 0.06, amplitude: 0.30)
            + Self.silence(seconds: 0.3)
        let clickUpdate = Self.feedChunked(&clickVad, audio: withClick)
        #expect(clickUpdate.clauses.count == 1)
        #expect(clickVad.finishTail() == nil, "brief 60ms key-click after committed clause must be rejected")

        var lowNoiseVad = ClauseVAD()
        let withLowNoise = Self.silence(seconds: 0.3)
            + Self.speech(seconds: 2.3, amplitude: 0.35)
            + Self.silence(seconds: 0.65)
            + Self.speech(seconds: 0.30, amplitude: 0.028)
            + Self.silence(seconds: 0.2)
        let lowNoiseUpdate = Self.feedChunked(&lowNoiseVad, audio: withLowNoise)
        #expect(lowNoiseUpdate.clauses.count == 1)
        #expect(lowNoiseVad.finishTail() == nil, "low-energy noise below peak gate must be rejected")

        var realTailVad = ClauseVAD()
        let withRealTail = Self.silence(seconds: 0.3)
            + Self.speech(seconds: 2.3, amplitude: 0.25)
            + Self.silence(seconds: 0.65)
            + Self.speech(seconds: 0.35, amplitude: 0.20)
            + Self.silence(seconds: 0.2)
        let realTailUpdate = Self.feedChunked(&realTailVad, audio: withRealTail)
        #expect(realTailUpdate.clauses.count == 1)
        let realTail = realTailVad.finishTail()
        #expect(realTail != nil, "contiguous >= 180ms real speech after committed clause must be decoded")
        let tailSec = Double(realTail?.count ?? 0) / Double(Self.rate)
        #expect(tailSec >= 0.25 && tailSec <= 0.70)
    }

    @Test func adaptiveThresholdElevatesInNoisyRoomAndCapsAtCeiling() {
        let quiet = ClauseVAD.speechThreshold(noiseWindow: Array(repeating: 0.001, count: 250), runningPeak: 0.15)
        #expect(quiet >= 0.012 && quiet <= 0.018)

        let noisy = ClauseVAD.speechThreshold(noiseWindow: Array(repeating: 0.015, count: 250), runningPeak: 0.20)
        #expect(abs(noisy - 0.027) < 0.0005)

        let veryNoisy = ClauseVAD.speechThreshold(noiseWindow: Array(repeating: 0.05, count: 250), runningPeak: 0.40)
        #expect(veryNoisy == 0.040, "speech threshold must cap at 0.040")
    }

    @Test func clauseStitcherHandlesCJKASCIIAndContinuitySuffix() {
        #expect(ClauseStitcher.join(["今天天气不错，", "我们去公园。"]) == "今天天气不错，我们去公园。")
        #expect(ClauseStitcher.join(["Hello world.", "How are you?"]) == "Hello world. How are you?")
        #expect(ClauseStitcher.join(["我们在用", "WhisperKit", "做测试"]) == "我们在用WhisperKit做测试")
        #expect(ClauseStitcher.join(["", "  hello   world  ", "  foo  bar "]) == "hello world foo bar")
        #expect(ClauseStitcher.join(["Hello", ", world"]) == "Hello, world")

        #expect(ClauseStitcher.continuitySuffix(from: "今天我们测试了一下语音流式识别功能") == "试了一下语音流式识别功能")
        #expect(ClauseStitcher.continuitySuffix(from: "  short  ", maxChars: 12) == "short")
        #expect(ClauseStitcher.continuitySuffix(from: "   ") == "")
    }

    @Test func recognitionHintsWithSuffixRespectsWhisperPromptBudget() {
        let zhEmpty = RecognitionHints(language: .chinese).withSuffix("刚才测试了流式识别")
        #expect(zhEmpty.prompt == "以下是普通话的句子。刚才测试了流式识别")

        let enEmpty = RecognitionHints(language: .english).withSuffix("previous clause")
        #expect(enEmpty.prompt == "vious clause", "suffix must be capped to trailing 12 characters")

        let manyTerms = (0..<60).map { "TermNumber\($0)Identifier" }
        let budgeted = RecognitionHints(language: .chinese, vocabulary: manyTerms).withSuffix("这是最后十二个字符左右啊")
        let prompt = budgeted.prompt ?? ""
        #expect(prompt.count <= 200)
        #expect(prompt.utf8.count <= 360)
        #expect(prompt.hasSuffix("这是最后十二个字符左右啊"))
        #expect(prompt.contains("TermNumber0Identifier"))
    }

    @Test func pipelineUsesLiveSessionAndCancelsItOnTaskCancellation() async throws {
        let batchCalled = OSAllocatedUnfairLock(initialState: false)
        let session = ScriptedLiveSession(delay: .zero, result: .success("deploy it on Verso"))
        let transcriber = GuardBatchTranscriber(onBatch: { batchCalled.withLock { $0 = true } })
        let chat = EchoChat()
        let pipeline = Pipeline(transcriber: transcriber, chat: chat)

        var lexicon = Lexicon()
        lexicon.add("Vercel", misheard: ["Verso"], at: .now)
        let audio = AudioSamples(samples: Self.speech(seconds: 1.0))

        let result = try await pipeline.run(audio, .dictate, JobContext(lexicon: lexicon),
                                            budget: .seconds(5), liveSession: session)
        #expect(!batchCalled.withLock { $0 }, "liveSession must bypass batch transcriber.transcribe")
        #expect(await session.finishedCount == 1)
        #expect(result.transcript == "deploy it on Vercel")
        #expect(result.output == .insert("deploy it on Vercel"))

        let slowSession = ScriptedLiveSession(delay: .seconds(5), result: .success("late"))
        let task = Task { () async throws(PipelineFailure) -> PipelineResult in
            try await pipeline.run(audio, .dictate, JobContext(), budget: .seconds(10), liveSession: slowSession)
        }
        try await Task.sleep(for: .milliseconds(30))
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("expected cancellation")
        } catch let failure as PipelineFailure {
            #expect(failure == PipelineFailure(reason: .cancelled, stage: .transcribing, transcript: nil))
        }
        for _ in 0..<40 where await slowSession.cancelledCount == 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await slowSession.cancelledCount >= 1)
    }
}

private struct GuardBatchTranscriber: Transcriber {
    let onBatch: @Sendable () -> Void
    func transcribe(_ audio: AudioSamples, hints: RecognitionHints) async throws(EngineError) -> String {
        onBatch()
        return "batch"
    }
}

private struct EchoChat: ChatModel {
    func reply(to prompt: Prompt) async throws(EngineError) -> String {
        guard let start = prompt.user.range(of: "<transcription>"),
              let end = prompt.user.range(of: "</transcription>") else { return "" }
        return String(prompt.user[start.upperBound..<end.lowerBound])
    }
}

private actor ScriptedLiveSession: TranscriptionSession {
    let delay: Duration
    let result: Result<String, EngineError>
    private(set) var finishedCount = 0
    private(set) var cancelledCount = 0

    init(delay: Duration, result: Result<String, EngineError>) {
        self.delay = delay
        self.result = result
    }

    func feed(_ samples: [Float]) async {}

    func finish() async throws(EngineError) -> String {
        finishedCount += 1
        if delay > .zero {
            do { try await Task.sleep(for: delay) } catch { throw .cancelled }
        }
        return try result.get()
    }

    func cancel() async {
        cancelledCount += 1
    }
}
