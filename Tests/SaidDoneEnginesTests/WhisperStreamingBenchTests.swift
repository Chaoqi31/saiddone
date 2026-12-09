import Foundation
import SaidDoneCore
import Testing
@testable import SaidDoneEngines

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["SAIDDONE_LIVE_STREAM_BENCH"] != nil))
struct WhisperStreamingBenchTests {
    private static func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static func ms(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1_000.0 + Double(duration.components.attoseconds) / 1e15
    }

    @Test func measureRealWhisperCompactBatchVsStreamingPostStopLatency() async throws {
        let files = ModelFiles.standard
        let model = WhisperModel.largeV3TurboCompact
        try #require(files.isInstalled(.whisper(model)), "whisper:compact must be installed for live streaming benchmark")

        let transcriber = WhisperKitTranscriber(model: model, files: files)
        try await transcriber.load()

        let root = Self.repoRoot()
        var targets: [(name: String, url: URL)] = [
            ("c1.m4a", root.appending(path: "audios/c1.m4a")),
            ("c5.m4a", root.appending(path: "audios/c5.m4a")),
        ]
        if let extra = ProcessInfo.processInfo.environment["SAIDDONE_LIVE_STREAM_EXTRA_AUDIO"], !extra.isEmpty {
            let url = URL(fileURLWithPath: extra)
            targets.append((url.lastPathComponent, url))
        }

        let runs = max(1, Int(ProcessInfo.processInfo.environment["SAIDDONE_LIVE_STREAM_RUNS"] ?? "3") ?? 3)
        let hints = RecognitionHints(language: .chinese, vocabulary: ["SaidDone", "WhisperKit"])
        let clock = ContinuousClock()

        let warmupAudio = try AudioCodec.read(targets[0].url)
        _ = try await transcriber.transcribe(warmupAudio.trimmedSilence(), hints: hints)

        print("========== WHISPER COMPACT LIVE STREAMING PROOF ==========")
        for target in targets {
            let audio = try AudioCodec.read(target.url)
            var batchTimes: [Double] = []
            var streamTimes: [Double] = []
            var lastBatchText = ""
            var lastStreamText = ""

            for _ in 0..<runs {
                let batchStart = clock.now
                lastBatchText = try await transcriber.transcribe(audio.trimmedSilence(), hints: hints)
                batchTimes.append(Self.ms(batchStart.duration(to: clock.now)))

                let session = try await transcriber.startSession(hints: hints)
                let chunkSize = 640
                let feedStart = clock.now
                var offset = 0
                var chunkIndex = 0
                while offset < audio.samples.count {
                    let end = min(audio.samples.count, offset + chunkSize)
                    await session.feed(Array(audio.samples[offset..<end]))
                    offset = end
                    chunkIndex += 1
                    let targetTime = feedStart.advanced(by: .milliseconds(chunkIndex * 40))
                    let now = clock.now
                    if now < targetTime {
                        try await Task.sleep(for: now.duration(to: targetTime))
                    }
                }
                let stopTime = clock.now
                lastStreamText = try await session.finish()
                streamTimes.append(Self.ms(stopTime.duration(to: clock.now)))
            }

            let batchSorted = batchTimes.sorted()
            let streamSorted = streamTimes.sorted()
            let batchMed = batchSorted[batchSorted.count / 2]
            let streamMed = streamSorted[streamSorted.count / 2]
            let speedup = streamMed > 0 ? batchMed / streamMed : 0

            print(String(format: "CLIP %@ (%.2fs) runs=%d", target.name, audio.duration, runs))
            print(String(format: "  BATCH_POST_STOP     median=%.1fms range=%.1f..%.1fms", batchMed, batchSorted.first ?? 0, batchSorted.last ?? 0))
            print(String(format: "  STREAMING_POST_STOP median=%.1fms range=%.1f..%.1fms (%.2fx faster)", streamMed, streamSorted.first ?? 0, streamSorted.last ?? 0, speedup))
            print("  BATCH_TEXT:  \(lastBatchText)")
            print("  STREAM_TEXT: \(lastStreamText)")

            #expect(!lastBatchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(!lastStreamText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        print("==========================================================")
    }
}
