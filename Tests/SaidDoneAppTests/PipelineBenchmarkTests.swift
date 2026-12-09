import AppKit
import AVFoundation
import Foundation
import os
import SaidDoneCore
import Testing
@testable import SaidDoneApp
@testable import SaidDoneEngines

/// Frozen Release-mode benchmark harness for SaidDone's Input -> Intermediate -> Output pipeline.
/// Opt in via `SAIDDONE_BENCH=1` and run in Release mode (`./scripts/bench-pipeline.sh`).
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["SAIDDONE_BENCH"] != nil))
struct PipelineBenchmarkTests {
    private static let warmupRuns = 2
    private static let measuredRuns = max(7, Int(ProcessInfo.processInfo.environment["SAIDDONE_BENCH_RUNS"] ?? "9") ?? 9)

    private struct Stats {
        let name: String
        let unit: String
        let samples: [Double]
        let errors: Int
        let workCount: Int

        var sorted: [Double] { samples.sorted() }
        var median: Double {
            let s = sorted
            guard !s.isEmpty else { return 0 }
            let mid = s.count / 2
            return s.count.isMultiple(of: 2) ? (s[mid - 1] + s[mid]) / 2 : s[mid]
        }
        var minVal: Double { sorted.first ?? 0 }
        var maxVal: Double { sorted.last ?? 0 }

        func formattedLine() -> String {
            let med = String(format: "%.3f", median)
            let lo = String(format: "%.3f", minVal)
            let hi = String(format: "%.3f", maxVal)
            return "BENCH \(name) median=\(med)\(unit) range=\(lo)..\(hi)\(unit) runs=\(samples.count) errors=\(errors) work=\(workCount)"
        }
    }

    // MARK: - Fixtures

    private static func makeSpeechAudio(seconds: Double, leadSilence: Double, trailSilence: Double) -> AudioSamples {
        let rate = AudioSamples.targetSampleRate
        let total = Int(seconds * rate)
        let lead = Int(leadSilence * rate)
        let trailStart = max(lead, total - Int(trailSilence * rate))
        var samples = [Float](repeating: 0, count: total)
        let syllablePeriod = Int(0.52 * rate)
        let voicedLength = Int(0.40 * rate)
        for i in 0..<total {
            let t = Double(i) / rate
            if i < lead || i >= trailStart {
                samples[i] = Float(0.00015 * sin(2.0 * .pi * 60.0 * t))
            } else {
                let offset = (i - lead) % syllablePeriod
                if offset < voicedLength {
                    let env = Float(sin(.pi * Double(offset) / Double(voicedLength)))
                    let wave = Float(0.22 * sin(2.0 * .pi * 180.0 * t)
                                     + 0.11 * sin(2.0 * .pi * 440.0 * t)
                                     + 0.05 * sin(2.0 * .pi * 1200.0 * t))
                    samples[i] = env * wave
                } else {
                    samples[i] = Float(0.0002 * sin(2.0 * .pi * 120.0 * t))
                }
            }
        }
        return AudioSamples(samples: samples, sampleRate: rate)
    }

    private static func make48kStereoBuffers(seconds: Double) throws -> [AVAudioPCMBuffer] {
        let rate: Double = 48_000
        let frameSize: AVAudioFrameCount = 2048
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: false))
        let count = Int((seconds * rate) / Double(frameSize))
        var buffers: [AVAudioPCMBuffer] = []
        buffers.reserveCapacity(count)
        for chunkIndex in 0..<count {
            let buf = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameSize))
            buf.frameLength = frameSize
            let left = buf.floatChannelData![0]
            let right = buf.floatChannelData![1]
            let base = chunkIndex * Int(frameSize)
            for i in 0..<Int(frameSize) {
                let t = Double(base + i) / rate
                let val = Float(0.25 * sin(2.0 * .pi * 220.0 * t))
                left[i] = val
                right[i] = val
            }
            buffers.append(buf)
        }
        return buffers
    }

    private static func makeLexicon(count: Int) -> Lexicon {
        let entries: [(String, [String])] = [
            ("SaidDone", ["said done", "赛当", "塞丹"]),
            ("WhisperKit", ["whisper kit", "微思帕"]),
            ("TypeScript", ["type script", "太普"]),
            ("Vercel", ["verso", "vessel"]),
            ("GitHub", ["get hub", "git hub"]),
            ("VS Code", ["vs code", "v s code"]),
            ("飞书", ["非舒", "飞树"]),
            ("通义千问", ["同义千文", "通意千问"]),
            ("JSON", []),
            ("OAuth", ["o auth"]),
            ("GraphQL", ["graph ql"]),
            ("Kubernetes", ["kuber netes", "酷伯"]),
            ("PostgreSQL", ["postgres ql", "波斯格雷"]),
            ("SwiftUI", ["swift ui", "斯威夫特"]),
            ("Cloudflare", ["cloud flare"]),
            ("FastAPI", ["fast api"]),
            ("PyTorch", ["pie torch"]),
            ("LangGraph", ["lang graph"]),
            ("DeepSeek", ["deep seek", "深度求索"]),
            ("Zhipu", ["智谱ai"]),
            ("Next.js", ["next js", "nextjs"]),
            ("TailwindCSS", ["tailwind css"]),
            ("Redis", ["red is"]),
            ("SQLite", ["sql lite", "sequel lite"]),
            ("CoreML", ["core ml"]),
            ("AVFoundation", ["av foundation"]),
            ("NSPasteboard", ["ns pasteboard"]),
            ("AXUIElement", ["ax ui element"]),
            ("WebSocket", ["web socket"]),
            ("OpenAI", ["open ai"]),
            ("Anthropic", ["an tropic"]),
            ("Claude", ["clod", "克劳德"]),
            ("Cursor", ["curser"]),
            ("Docker", ["docker hub"]),
            ("Terraform", ["terra form"]),
            ("Prometheus", ["prome theus"]),
            ("Grafana", ["gra fana"]),
            ("gRPC", ["g rpc"]),
            ("C++", ["c plus plus"]),
            ("Objective-C", ["objc++"]),
        ]
        var lexicon = Lexicon()
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        for (idx, item) in entries.prefix(count).enumerated() {
            lexicon.add(item.0, misheard: item.1, at: baseDate.addingTimeInterval(Double(idx)))
        }
        return lexicon
    }

    private nonisolated static let rawTranscript =
        "嗯，那个今天我们在 said done 里测试了 whisper kit 和 type script 的集成，然后把代码部署到 verso 上，"
        + "在 get hub 里发了一个 pr，记得同步到非舒群里，顺便测试一下 vs code 的 json 格式。谢谢大家观看。 谢谢"

    private nonisolated static let expectedCleaned40 =
        "嗯，那个今天我们在 SaidDone 里测试了 WhisperKit 和 TypeScript 的集成，然后把代码部署到 Vercel 上，"
        + "在 GitHub 里发了一个 pr，记得同步到飞书群里，顺便测试一下 VS Code 的 JSON 格式"

    private nonisolated static let expectedCleaned5 =
        "嗯，那个今天我们在 SaidDone 里测试了 WhisperKit 和 TypeScript 的集成，然后把代码部署到 Vercel 上，"
        + "在 GitHub 里发了一个 pr，记得同步到非舒群里，顺便测试一下 vs code 的 json 格式"

    private nonisolated static let polishedReply =
        "今天我们在 SaidDone 里测试了 WhisperKit 和 TypeScript 的集成，然后把代码部署到 Vercel 上，"
        + "在 GitHub 里发了一个 PR，记得同步到飞书群里，顺便测试一下 VS Code 的 JSON 格式。"

    private static func temporaryFolder(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "SaidDoneBench-\(label)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func ms(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1_000.0 + Double(duration.components.attoseconds) / 1e15
    }

    private static func us(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1_000_000.0 + Double(duration.components.attoseconds) / 1e12
    }

    private func measureSync(
        _ name: String,
        unit: String = "ms",
        divisor: Double = 1.0,
        body: () throws -> Int
    ) throws -> Stats {
        let clock = ContinuousClock()
        for _ in 0..<Self.warmupRuns {
            _ = try body()
        }
        var samples: [Double] = []
        samples.reserveCapacity(Self.measuredRuns)
        var errors = 0
        var totalWork = 0
        for _ in 0..<Self.measuredRuns {
            let start = clock.now
            do {
                let work = try body()
                let elapsed = start.duration(to: clock.now)
                if work <= 0 { errors += 1 }
                totalWork += work
                let value = unit == "us" ? Self.us(elapsed) / divisor : Self.ms(elapsed) / divisor
                samples.append(value)
            } catch {
                errors += 1
            }
        }
        return Stats(name: name, unit: unit, samples: samples, errors: errors, workCount: totalWork)
    }

    private func measureAsync(
        _ name: String,
        unit: String = "ms",
        divisor: Double = 1.0,
        body: () async throws -> Int
    ) async throws -> Stats {
        let clock = ContinuousClock()
        for _ in 0..<Self.warmupRuns {
            _ = try await body()
        }
        var samples: [Double] = []
        samples.reserveCapacity(Self.measuredRuns)
        var errors = 0
        var totalWork = 0
        for _ in 0..<Self.measuredRuns {
            let start = clock.now
            do {
                let work = try await body()
                let elapsed = start.duration(to: clock.now)
                if work <= 0 { errors += 1 }
                totalWork += work
                let value = unit == "us" ? Self.us(elapsed) / divisor : Self.ms(elapsed) / divisor
                samples.append(value)
            } catch {
                errors += 1
            }
        }
        return Stats(name: name, unit: unit, samples: samples, errors: errors, workCount: totalWork)
    }

    // MARK: - Frozen Benchmark Suite

    @Test func runFullPipelineBenchmark() async throws {
        #if DEBUG
        Issue.record("PipelineBenchmarkTests MUST run in Release mode (-c release), not DEBUG.")
        return
        #endif

        let audio12s = Self.makeSpeechAudio(seconds: 12.0, leadSilence: 1.5, trailSilence: 1.5)
        let audio45s = Self.makeSpeechAudio(seconds: 45.0, leadSilence: 2.5, trailSilence: 2.5)
        let buffers12s = try Self.make48kStereoBuffers(seconds: 12.0)
        let lexicon5 = Self.makeLexicon(count: 5)
        let lexicon40 = Self.makeLexicon(count: 40)
        let hints40 = RecognitionHints(language: .chinese, vocabulary: lexicon40.recognitionHints())
        let context40 = JobContext(
            language: .chinese,
            profile: "macOS Swift developer building SaidDone",
            tone: "Concise technical writing",
            lexicon: lexicon40
        )

        var report: [Stats] = []

        // M1: Audio Prep
        let m1Trim12 = try measureSync("M1_trim_12s", unit: "ms") {
            guard !audio12s.isEffectivelySilent else { return 0 }
            let trimmed = audio12s.trimmedSilence()
            guard trimmed.duration > 8.5, trimmed.duration < 9.8 else { return 0 }
            return trimmed.samples.count
        }
        report.append(m1Trim12)

        let m1Trim45 = try measureSync("M1_trim_45s", unit: "ms") {
            guard !audio45s.isEffectivelySilent else { return 0 }
            let trimmed = audio45s.trimmedSilence()
            guard trimmed.duration > 39.5, trimmed.duration < 41.0 else { return 0 }
            return trimmed.samples.count
        }
        report.append(m1Trim45)

        let m1Wav12 = try measureSync("M1_wav_12s", unit: "ms") {
            let wav = audio12s.wavData()
            guard wav.count == 44 + audio12s.samples.count * 2,
                  wav[0] == UInt8(ascii: "R"), wav[44] | wav[100_000] != 0 || wav.count > 44
            else { return 0 }
            return wav.count
        }
        report.append(m1Wav12)

        let m1Wav45 = try measureSync("M1_wav_45s", unit: "ms") {
            let wav = audio45s.wavData()
            guard wav.count == 44 + audio45s.samples.count * 2,
                  wav[0] == UInt8(ascii: "R")
            else { return 0 }
            return wav.count
        }
        report.append(m1Wav45)

        let wav12Size = audio12s.wavData().count
        let m1M4A12 = try measureSync("M1_m4a_12s", unit: "ms") {
            let data = try AudioCodec.m4a(audio12s)
            guard data.count > 1_000, data.count < wav12Size / 4 else { return 0 }
            return data.count
        }
        report.append(m1M4A12)

        let wav45Size = audio45s.wavData().count
        let m1M4A45 = try measureSync("M1_m4a_45s", unit: "ms") {
            let data = try AudioCodec.m4a(audio45s)
            guard data.count > 4_000, data.count < wav45Size / 4 else { return 0 }
            return data.count
        }
        report.append(m1M4A45)

        let dummySession = URLSession(configuration: .ephemeral)
        let volc = VolcengineTranscriber(appID: "", key: "bench-token", session: dummySession)
        let m1Volc12 = try measureSync("M1_volc_12s", unit: "ms") {
            let req = volc.request(audio12s, hints: hints40)
            guard let body = req.httpBody, body.count > 400_000 else { return 0 }
            return body.count
        }
        report.append(m1Volc12)

        let m1Volc45 = try measureSync("M1_volc_45s", unit: "ms") {
            let req = volc.request(audio45s, hints: hints40)
            guard let body = req.httpBody, body.count > 1_500_000 else { return 0 }
            return body.count
        }
        report.append(m1Volc45)

        let m1Capture12 = try measureSync("M1_capture_12s", unit: "ms") {
            let levelCount = OSAllocatedUnfairLock(initialState: 0)
            let capture = Capture(keep: true) { _ in
                levelCount.withLock { $0 += 1 }
            }
            for buf in buffers12s {
                capture.append(buf)
            }
            let out = capture.take()
            let levels = levelCount.withLock { $0 }
            guard out.count > 180_000, out.count < 200_000, levels == buffers12s.count else { return 0 }
            return out.count
        }
        report.append(m1Capture12)

        // M2: Text Intermediate (50 calls per sample for high-resolution timing)
        let textBatch = 50
        let m2Text5 = try measureSync("M2_text_5terms", unit: "us", divisor: Double(textBatch)) {
            var work = 0
            for _ in 0..<textBatch {
                let cleaned = lexicon5.correct(ASRCleanup.strip(Self.rawTranscript))
                guard cleaned == Self.expectedCleaned5, !Transcript.isFillerOnly(cleaned) else { return 0 }
                work += cleaned.utf8.count
            }
            return work
        }
        report.append(m2Text5)

        let m2Text40 = try measureSync("M2_text_40terms", unit: "us", divisor: Double(textBatch)) {
            var work = 0
            for _ in 0..<textBatch {
                let cleaned = lexicon40.correct(ASRCleanup.strip(Self.rawTranscript))
                guard cleaned == Self.expectedCleaned40, !Transcript.isFillerOnly(cleaned) else { return 0 }
                work += cleaned.utf8.count
            }
            return work
        }
        report.append(m2Text40)

        let m2Hints40 = try measureSync("M2_hints_40terms", unit: "us", divisor: Double(textBatch)) {
            var work = 0
            for _ in 0..<textBatch {
                let vocab = lexicon40.recognitionHints()
                let prompt = RecognitionHints(language: .chinese, vocabulary: vocab).prompt
                let pTerms = lexicon40.promptTerms()
                guard let prompt, prompt.count <= 200, pTerms.count == 40 else { return 0 }
                work += prompt.utf8.count + pTerms.count
            }
            return work
        }
        report.append(m2Hints40)

        let stubPipeline = Pipeline(
            transcriber: BenchStubTranscriber(text: Self.rawTranscript),
            chat: BenchStubChat(text: Self.polishedReply)
        )
        let m2Pipeline12 = try await measureAsync("M2_pipeline_12s", unit: "ms") {
            let result = try await stubPipeline.run(audio12s, .dictate, context40, budget: .seconds(10))
            guard result.transcript == Self.expectedCleaned40,
                  result.output == .insert(Self.polishedReply)
            else { return 0 }
            return result.transcript.utf8.count
        }
        report.append(m2Pipeline12)

        // M3: App stop-to-ASR critical path + HistoryStore + M5 Combined End-to-End
        let histFolder = try Self.temporaryFolder("history")
        defer { try? FileManager.default.removeItem(at: histFolder) }
        let histStore = HistoryStore(folder: histFolder)
        let m3HistoryOpen = try await measureAsync("M3_history_open_pending", unit: "ms") {
            let id = UUID()
            let entry = HistoryEntry(id: id, created: .now, request: .dictate, app: "com.apple.TextEdit",
                                     audioSeconds: audio12s.duration, hasAudio: false)
            await histStore.openPending(entry)
            await histStore.enqueueAudio(audio12s, for: id)
            let saved = await histStore.entry(id)
            guard saved != nil else { return 0 }
            // Drain outside? No, measure openPending+enqueueAudio only, then close cleanly below.
            return 1
        }
        // Wait for any background audio encodes on histStore before cleanup
        await histStore.deleteAll()
        report.append(m3HistoryOpen)

        // Real Dictation E2E benchmark (measures M3_stop_to_transcribing, M3_stop_to_asr_http,
        // M5_asr_to_llm, M5_llm_to_deliver, and M5_e2e_cloud_asr in one integrated realistic flow!)
        let e2eResult = try await runDictationE2EBenchmark(audio12s: audio12s, lexicon: lexicon40)
        report.append(contentsOf: e2eResult)

        // M4: Output delivery (isolated named pasteboard, realistic 3-type clipboard including ConcealedType)
        let pb = NSPasteboard(name: .init("SaidDoneBenchPB-\(UUID().uuidString)"))
        let seedPasteboard: () -> Void = {
            pb.clearContents()
            let item = NSPasteboardItem()
            item.setString("previous user clipboard text with context", forType: .string)
            item.setData(Data("{\\rtf1\\ansi previous rtf}".utf8), forType: .rtf)
            item.setData(Data(), forType: PasteboardSnapshot.concealedType)
            pb.writeObjects([item])
        }

        let m4SnapshotRestore = try measureSync("M4_inserter_snapshot_restore", unit: "ms") {
            seedPasteboard()
            let snap = PasteboardSnapshot(pb)
            pb.clearContents()
            pb.setString("temporary", forType: .string)
            let ok = snap.restore(to: pb)
            let restored = pb.pasteboardItems?.first
            guard ok,
                  restored?.string(forType: .string) == "previous user clipboard text with context",
                  restored?.data(forType: PasteboardSnapshot.concealedType) == Data()
            else { return 0 }
            return 3
        }
        report.append(m4SnapshotRestore)

        let m4PasteSync = try await measureAsync("M4_inserter_paste_sync", unit: "ms") {
            seedPasteboard()
            var received = ""
            let inserter = Inserter(
                pasteboard: pb,
                isTrusted: { true },
                hasEditableTarget: { true },
                sendPaste: { received = pb.string(forType: .string) ?? "" },
                restoreGraceAfterRead: .milliseconds(5),
                restoreFallbackDelay: .milliseconds(50)
            )
            let res = inserter.paste(Self.polishedReply)
            guard res == .pasted, received == Self.polishedReply else { return 0 }
            return received.utf8.count
        }
        report.append(m4PasteSync)

        // Synthetic local-ASR combined non-model overhead:
        // stop->transcribing + full local-stub Pipeline.run (includes trim+cleanup+lexicon+prompt+parse) + inserter paste
        let stopToTranscribingSamples = e2eResult.first { $0.name == "M3_dictation_stop_to_transcribing" }?.samples ?? []
        let combinedLocalSamples = zip(zip(stopToTranscribingSamples, m2Pipeline12.samples), m4PasteSync.samples)
            .map { $0.0 + $0.1 + $1 }
        let m5LocalSynth = Stats(
            name: "M5_combined_local_asr_overhead",
            unit: "ms",
            samples: combinedLocalSamples,
            errors: (e2eResult.first { $0.name == "M3_dictation_stop_to_transcribing" }?.errors ?? 0)
                + m2Pipeline12.errors + m4PasteSync.errors,
            workCount: combinedLocalSamples.count
        )
        report.append(m5LocalSynth)

        print("========== SAIDDONE RELEASE BENCHMARK SUMMARY ==========")
        print("BUILD_MODE=RELEASE warmup=\(Self.warmupRuns) runs=\(Self.measuredRuns)")
        for stat in report {
            print(stat.formattedLine())
            #expect(stat.errors == 0, "\(stat.name) had \(stat.errors) errors")
            #expect(stat.workCount > 0, "\(stat.name) recorded 0 work units")
        }
        print("========================================================")
    }

    // MARK: - Integrated Dictation E2E Benchmark

    private func runDictationE2EBenchmark(audio12s: AudioSamples, lexicon: Lexicon) async throws -> [Stats] {
        let folder = try Self.temporaryFolder("e2e")
        defer { try? FileManager.default.removeItem(at: folder) }

        let clock = ContinuousClock()
        let timestamps = OSAllocatedUnfairLock(initialState: E2ETimestamps())

        let server = BenchStubServer { req in
            let now = clock.now
            let path = req.url?.path ?? ""
            if path.hasSuffix("/audio/transcriptions") {
                timestamps.withLock { $0.asrReceived = now }
                let body = try! JSONSerialization.data(withJSONObject: ["text": Self.rawTranscript])
                let replyTime = clock.now
                timestamps.withLock { $0.asrReplied = replyTime }
                return (200, body)
            } else if path.hasSuffix("/chat/completions") {
                timestamps.withLock { $0.llmReceived = now }
                let body = try! JSONSerialization.data(withJSONObject: [
                    "choices": [["message": ["content": Self.polishedReply]]],
                ])
                let replyTime = clock.now
                timestamps.withLock { $0.llmReplied = replyTime }
                return (200, body)
            } else if path.hasSuffix("/models") {
                return (200, try! JSONSerialization.data(withJSONObject: ["data": [["id": "m1"]]]))
            }
            return (404, Data())
        }

        let settings = SettingsStore(url: folder.appending(path: "settings.json"))
        let endpoint = CloudEndpoint(vendor: "openai", baseURL: server.baseURL, model: "bench-model")
        settings.prefs.speech = .cloud(endpoint)
        settings.prefs.ai = .cloud(endpoint)
        settings.prefs.spokenLanguage = .fixed(.chinese)
        settings.prefs.sounds = false
        settings.prefs.muteWhileRecording = false
        settings.prefs.learnFromCorrections = false
        settings.prefs.personalization.profile = "macOS Swift developer"

        let vault = Vault(item: nil)
        vault.setKey("bench-key", for: "openai")
        let dictionary = DictionaryStore(url: folder.appending(path: "dictionary.json"))
        dictionary.lexicon = lexicon
        let history = HistoryStore(folder: folder.appending(path: "history"))
        let engines = Engines(files: ModelFiles(root: folder), makeSession: { _ in server.session }, idleTimeout: nil)

        let pb = NSPasteboard(name: .init("SaidDoneBenchE2E-\(UUID().uuidString)"))
        let deliveredText = OSAllocatedUnfairLock(initialState: "")
        let inserter = Inserter(
            pasteboard: pb,
            isTrusted: { true },
            hasEditableTarget: { true },
            sendPaste: {
                let text = pb.string(forType: .string) ?? ""
                let now = clock.now
                deliveredText.withLock { $0 = text }
                timestamps.withLock { $0.delivered = now }
            },
            restoreGraceAfterRead: .milliseconds(5),
            restoreFallbackDelay: .milliseconds(50)
        )

        let backend = BenchRecorderBackend(audio12s: audio12s)
        let recorder = Recorder(backend: backend, isAuthorized: { true }, observeDevices: false)
        let permissions = PermissionsModel(probe: .fixed(microphone: .authorized, accessibility: true))
        let library = ModelLibrary(files: ModelFiles(root: folder))
        let setup = SetupStatus(settings: settings, vault: vault, library: library, permissions: permissions)
        let answers = AnswerPanel(inserter: inserter)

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

        var stopToTranscribing: [Double] = []
        var stopToASRHttp: [Double] = []
        var asrToLLM: [Double] = []
        var llmToDeliver: [Double] = []
        var e2eTotal: [Double] = []
        var errors = 0
        var workCount = 0

        let totalIterations = Self.warmupRuns + Self.measuredRuns
        for iter in 0..<totalIterations {
            pb.clearContents()
            pb.setString("user clipboard", forType: .string)
            deliveredText.withLock { $0 = "" }
            timestamps.withLock { $0 = E2ETimestamps() }

            // Start recording and wait until mock backend has loaded the 12s audio into Capture.
            dictation.start(.dictation)
            for _ in 0..<200 where !recorder.isRecording {
                await Task.yield()
                try? await Task.sleep(for: .milliseconds(1))
            }
            guard recorder.isRecording else {
                if iter >= Self.warmupRuns { errors += 1 }
                continue
            }

            // Watch phase transition to .processing(.transcribing) via Observation without polling delay.
            let transcribingEntered = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)
            let watcher = PhaseWatcher(dictation: dictation) { phase in
                if case .processing(.transcribing) = phase {
                    transcribingEntered.withLock { if $0 == nil { $0 = clock.now } }
                }
            }
            watcher.start()

            let tStop = clock.now
            dictation.finish()

            // Wait for delivery AND job completion (phase == .idle) so background tasks drain before next run.
            var waited = 0
            while dictation.phase != .idle && waited < 5_000 {
                await Task.yield()
                if timestamps.withLock({ $0.delivered != nil }) {
                    try? await Task.sleep(for: .milliseconds(1))
                } else {
                    try? await Task.sleep(for: .microseconds(200))
                }
                waited += 1
            }

            let snap = timestamps.withLock { $0 }
            watcher.stop()
            let tTrans = transcribingEntered.withLock { $0 }
            let gotText = deliveredText.withLock { $0 }

            if iter >= Self.warmupRuns {
                guard gotText == Self.polishedReply,
                      let tASR = snap.asrReceived,
                      let tASRReply = snap.asrReplied,
                      let tLLM = snap.llmReceived,
                      let tLLMReply = snap.llmReplied,
                      let tDel = snap.delivered
                else {
                    errors += 1
                    continue
                }
                let transInstant = tTrans ?? tASR
                stopToTranscribing.append(Self.ms(tStop.duration(to: transInstant)))
                stopToASRHttp.append(Self.ms(tStop.duration(to: tASR)))
                asrToLLM.append(Self.ms(tASRReply.duration(to: tLLM)))
                llmToDeliver.append(Self.ms(tLLMReply.duration(to: tDel)))
                e2eTotal.append(Self.ms(tStop.duration(to: tDel)))
                workCount += gotText.utf8.count
            }
        }

        return [
            Stats(name: "M3_dictation_stop_to_transcribing", unit: "ms", samples: stopToTranscribing, errors: errors, workCount: workCount),
            Stats(name: "M3_dictation_stop_to_asr_http", unit: "ms", samples: stopToASRHttp, errors: errors, workCount: workCount),
            Stats(name: "M5_asr_done_to_llm_start", unit: "ms", samples: asrToLLM, errors: errors, workCount: workCount),
            Stats(name: "M5_llm_done_to_delivered", unit: "ms", samples: llmToDeliver, errors: errors, workCount: workCount),
            Stats(name: "M5_e2e_cloud_asr_total", unit: "ms", samples: e2eTotal, errors: errors, workCount: workCount),
        ]
    }
}

// MARK: - Benchmark Support Types

@MainActor
private final class PhaseWatcher {
    private let dictation: Dictation
    private let onPhase: @MainActor (Dictation.Phase) -> Void
    private var active = false

    init(dictation: Dictation, onPhase: @escaping @MainActor (Dictation.Phase) -> Void) {
        self.dictation = dictation
        self.onPhase = onPhase
    }

    func start() {
        active = true
        step()
    }

    func stop() {
        active = false
    }

    private func step() {
        guard active else { return }
        let current = withObservationTracking {
            dictation.phase
        } onChange: { [weak self] in
            Task { @MainActor in self?.step() }
        }
        onPhase(current)
    }
}

private struct E2ETimestamps: Sendable {
    var asrReceived: ContinuousClock.Instant?
    var asrReplied: ContinuousClock.Instant?
    var llmReceived: ContinuousClock.Instant?
    var llmReplied: ContinuousClock.Instant?
    var delivered: ContinuousClock.Instant?
}

private struct BenchStubTranscriber: Transcriber {
    let text: String
    func transcribe(_ audio: AudioSamples, hints: RecognitionHints) async throws(EngineError) -> String {
        text
    }
}

private struct BenchStubChat: ChatModel {
    let text: String
    func reply(to prompt: Prompt) async throws(EngineError) -> String {
        text
    }
}

private final class BenchRecorderBackend: RecorderBackend, @unchecked Sendable {
    private let buffer: AVAudioPCMBuffer

    init(audio12s: AudioSamples) {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: audio12s.sampleRate, channels: 1, interleaved: false)!
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(audio12s.samples.count))!
        buf.frameLength = AVAudioFrameCount(audio12s.samples.count)
        audio12s.samples.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress {
                buf.floatChannelData![0].update(from: base, count: ptr.count)
            }
        }
        self.buffer = buf
    }

    func cancelUpTo(_ generation: Int) {}

    func start(generation: Int, device: String?, bluetooth: Bool, keep: Bool, capture: Capture,
               onCaptureLost: @escaping @Sendable (Int) -> Void) async -> BackendStartOutcome {
        capture.append(buffer)
        return .started
    }

    func stop(generation: Int) {}
}

private final class BenchStubServer: @unchecked Sendable {
    let host = "\(UUID().uuidString.lowercased()).bench.test"
    var baseURL: URL { URL(string: "https://\(host)/v1")! }
    let session: URLSession
    private let respond: @Sendable (URLRequest) -> (Int, Data)

    init(_ respond: @escaping @Sendable (URLRequest) -> (Int, Data)) {
        self.respond = respond
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BenchStubProtocol.self]
        self.session = URLSession(configuration: config)
        BenchStubProtocol.register(self)
    }

    fileprivate func handle(_ request: URLRequest) -> (Int, Data) {
        respond(request)
    }
}

private final class BenchStubProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var servers: [String: BenchStubServer] = [:]

    static func register(_ server: BenchStubServer) {
        lock.withLock { servers[server.host] = server }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let host = request.url?.host, let server = Self.lock.withLock({ Self.servers[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        // Drain body stream if present so upload work definitely happens.
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buf = [UInt8](repeating: 0, count: 64 * 1024)
            while stream.hasBytesAvailable {
                if stream.read(&buf, maxLength: buf.count) <= 0 { break }
            }
        }
        let (status, body) = server.handle(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
