import Accelerate
import Foundation

/// Pure, deterministic streaming voice-activity clause splitter for 16 kHz mono PCM audio.
/// Tracks an adaptive rolling noise floor, emits clauses on dual-pause boundaries or forced
/// 12-second low-energy splits, gates early language detection on real voiced speech, and
/// rejects brief trailing clicks/noise on stop.
public struct ClauseVAD: Sendable {
    public struct Update: Equatable, Sendable {
        public var clauses: [[Float]]
        public var earlyLanguageAudio: [Float]?

        public init(clauses: [[Float]] = [], earlyLanguageAudio: [Float]? = nil) {
            self.clauses = clauses
            self.earlyLanguageAudio = earlyLanguageAudio
        }
    }

    private struct FrameInfo: Sendable {
        let startSample: Int
        let rms: Float
    }

    public static let sampleRate: Int = 16_000
    public static let frameSamples: Int = 480
    public static let padSamples: Int = 1_920
    public static let noiseWindowFrames: Int = 250
    public static let shortPauseFrames: Int = 9
    public static let shortPauseMinClauseDuration: Double = 4.5
    public static let longPauseFrames: Int = 18
    public static let longPauseMinClauseDuration: Double = 2.0
    public static let forcedSplitDuration: Double = 12.0
    public static let forcedSplitSearchFrames: Int = 100
    public static let earlyLanguageMinVoicedFrames: Int = 67
    public static let tailMinContiguousFrames: Int = 6

    private var samples: [Float] = []
    private var baseSampleOffset: Int = 0
    private var processedSample: Int = 0
    private var committedSample: Int = 0

    private var noiseWindow: [Float] = []
    private var noiseWindowCursor: Int = 0
    private var runningPeak: Float = 0

    private var frameHistory: [FrameInfo] = []
    private var clauseSpeechStart: Int?
    private var silenceStartSample: Int?
    private var silenceFrames: Int = 0

    private var firstSpeechSample: Int?
    private var voicedFramesTotal: Int = 0
    private var earlyLanguageEmitted: Bool = false

    public init() {
        noiseWindow.reserveCapacity(Self.noiseWindowFrames)
    }

    public var totalSamples: Int { baseSampleOffset + samples.count }

    public var currentSpeechThreshold: Float {
        Self.speechThreshold(noiseWindow: noiseWindow, runningPeak: runningPeak)
    }

    /// Appends 16 kHz mono PCM samples and emits any closed clauses plus a one-shot
    /// early language-detection slice once cumulative voiced speech reaches 2.0 s.
    public mutating func append(_ chunk: [Float]) -> Update {
        guard !chunk.isEmpty else { return Update() }
        samples.append(contentsOf: chunk)

        var clauses: [[Float]] = []
        var earlyAudio: [Float]?
        let endTotal = totalSamples

        while processedSample + Self.frameSamples <= endTotal {
            let frameStart = processedSample
            let frameEnd = frameStart + Self.frameSamples
            let localStart = frameStart - baseSampleOffset
            let rms = Self.frameRMS(samples, start: localStart, count: Self.frameSamples)

            frameHistory.append(FrameInfo(startSample: frameStart, rms: rms))
            recordNoiseSample(rms)
            if rms > runningPeak { runningPeak = rms }

            let threshold = Self.speechThreshold(noiseWindow: noiseWindow, runningPeak: runningPeak)
            let isSpeech = rms >= threshold

            if isSpeech {
                if clauseSpeechStart == nil { clauseSpeechStart = frameStart }
                if firstSpeechSample == nil { firstSpeechSample = frameStart }
                silenceFrames = 0
                silenceStartSample = nil
                voicedFramesTotal += 1

                if !earlyLanguageEmitted, voicedFramesTotal >= Self.earlyLanguageMinVoicedFrames {
                    earlyLanguageEmitted = true
                    let anchor = firstSpeechSample ?? frameStart
                    let lo = max(baseSampleOffset, anchor - Self.padSamples)
                    let maxWindow = Self.sampleRate * 30
                    let boundedLo = max(lo, frameEnd - maxWindow)
                    earlyAudio = slice(boundedLo..<frameEnd)
                }
            } else if clauseSpeechStart != nil {
                if silenceFrames == 0 { silenceStartSample = frameStart }
                silenceFrames += 1
            }

            if let speechStart = clauseSpeechStart {
                if let silenceStart = silenceStartSample {
                    let speechDuration = Double(silenceStart - speechStart) / Double(Self.sampleRate)
                    let shortPauseTriggered = silenceFrames >= Self.shortPauseFrames
                        && speechDuration >= Self.shortPauseMinClauseDuration
                    let longPauseTriggered = silenceFrames >= Self.longPauseFrames
                        && speechDuration >= Self.longPauseMinClauseDuration

                    if shortPauseTriggered || longPauseTriggered {
                        let cutSample = silenceStart + (frameEnd - silenceStart) / 2
                        let lo = max(committedSample, speechStart - Self.padSamples)
                        let hi = min(frameEnd, cutSample + Self.padSamples)
                        if hi > lo {
                            clauses.append(slice(lo..<hi))
                        }
                        advanceCommit(to: cutSample)
                        clauseSpeechStart = nil
                        silenceStartSample = nil
                        silenceFrames = 0
                    }
                }

                if let activeSpeechStart = clauseSpeechStart {
                    let elapsed = Double(frameEnd - activeSpeechStart) / Double(Self.sampleRate)
                    if elapsed >= Self.forcedSplitDuration {
                        let cutSample: Int
                        if let silenceStart = silenceStartSample, silenceFrames >= Self.longPauseFrames {
                            cutSample = min(frameEnd, silenceStart + (Self.longPauseFrames * Self.frameSamples) / 2)
                        } else {
                            cutSample = forcedSplitCutSample(speechStart: activeSpeechStart, frameEnd: frameEnd)
                        }
                        let lo = max(committedSample, activeSpeechStart - Self.padSamples)
                        let hi = min(frameEnd, cutSample + Self.padSamples)
                        if hi > lo {
                            clauses.append(slice(lo..<hi))
                        }
                        advanceCommit(to: cutSample)
                        rebuildClauseStateAfterCommit(threshold: threshold)
                    }
                }
            }

            processedSample = frameEnd
        }

        return Update(clauses: clauses, earlyLanguageAudio: earlyAudio)
    }

    /// Returns any remaining spoken tail after recording ends, or `nil` when nothing worth decoding remains.
    /// - When no prior clause was committed (`committedSample == 0`), returns the full silence-trimmed audio
    ///   so short clips match batch transcription with zero regression.
    /// - When prior clauses were committed (`committedSample > 0`), requires a contiguous run of >= 6 frames
    ///   (>= 180 ms) above `speechThreshold` whose peak RMS meets the click-proof energy gate.
    public mutating func finishTail() -> [Float]? {
        let endTotal = totalSamples
        guard committedSample < endTotal else { return nil }

        if committedSample == 0 {
            let full = AudioSamples(samples: samples, sampleRate: Double(Self.sampleRate))
            advanceCommit(to: endTotal)
            clauseSpeechStart = nil
            silenceStartSample = nil
            silenceFrames = 0
            guard !full.isEffectivelySilent else { return nil }
            let trimmed = full.trimmedSilence().samples
            return trimmed.isEmpty ? nil : trimmed
        }

        let threshold = Self.speechThreshold(noiseWindow: noiseWindow, runningPeak: runningPeak)
        let requiredPeak = max(threshold * 1.25, min(Float(0.040), runningPeak * 0.12))

        var firstQualifyingStart: Int?
        var lastQualifyingEnd: Int?
        var runStart = 0
        var runLength = 0
        var runPeak: Float = 0

        func flushRun(lastFrameEnd: Int) {
            if runLength >= Self.tailMinContiguousFrames && runPeak >= requiredPeak {
                if firstQualifyingStart == nil { firstQualifyingStart = runStart }
                lastQualifyingEnd = lastFrameEnd
            }
            runLength = 0
            runPeak = 0
        }

        var prevFrameEnd = committedSample
        for frame in frameHistory where frame.startSample >= committedSample {
            if frame.rms >= threshold {
                if runLength == 0 { runStart = frame.startSample }
                runLength += 1
                if frame.rms > runPeak { runPeak = frame.rms }
                prevFrameEnd = frame.startSample + Self.frameSamples
            } else if runLength > 0 {
                flushRun(lastFrameEnd: prevFrameEnd)
            }
        }
        if runLength > 0 {
            flushRun(lastFrameEnd: prevFrameEnd)
        }

        defer {
            advanceCommit(to: endTotal)
            clauseSpeechStart = nil
            silenceStartSample = nil
            silenceFrames = 0
        }

        guard let start = firstQualifyingStart, let end = lastQualifyingEnd else {
            return nil
        }
        let lo = max(committedSample, start - Self.padSamples)
        let hi = min(endTotal, end + Self.padSamples)
        guard hi > lo else { return nil }
        return slice(lo..<hi)
    }

    public mutating func reset() {
        samples.removeAll(keepingCapacity: false)
        baseSampleOffset = 0
        processedSample = 0
        committedSample = 0
        noiseWindow.removeAll(keepingCapacity: false)
        noiseWindowCursor = 0
        runningPeak = 0
        frameHistory.removeAll(keepingCapacity: false)
        clauseSpeechStart = nil
        silenceStartSample = nil
        silenceFrames = 0
        firstSpeechSample = nil
        voicedFramesTotal = 0
        earlyLanguageEmitted = false
    }

    private mutating func recordNoiseSample(_ rms: Float) {
        if noiseWindow.count < Self.noiseWindowFrames {
            noiseWindow.append(rms)
        } else {
            noiseWindow[noiseWindowCursor] = rms
            noiseWindowCursor = (noiseWindowCursor + 1) % Self.noiseWindowFrames
        }
    }

    private func forcedSplitCutSample(speechStart: Int, frameEnd: Int) -> Int {
        let minCutFrameStart = max(committedSample, speechStart + Self.frameSamples)
        let searchWindow = frameHistory.suffix(Self.forcedSplitSearchFrames)
        var bestFrame: FrameInfo?
        for frame in searchWindow where frame.startSample >= minCutFrameStart {
            if let currentBest = bestFrame {
                if frame.rms < currentBest.rms { bestFrame = frame }
            } else {
                bestFrame = frame
            }
        }
        if let bestFrame {
            return min(frameEnd, bestFrame.startSample + Self.frameSamples / 2)
        }
        return frameEnd
    }

    private mutating func advanceCommit(to newCommit: Int) {
        guard newCommit > committedSample else { return }
        committedSample = newCommit
        frameHistory.removeAll { $0.startSample + Self.frameSamples <= committedSample }

        let safeCompactTarget: Int
        if earlyLanguageEmitted {
            safeCompactTarget = committedSample
        } else if let firstSpeech = firstSpeechSample {
            safeCompactTarget = min(committedSample, max(baseSampleOffset, firstSpeech - Self.padSamples))
        } else {
            safeCompactTarget = committedSample
        }

        let dropCount = safeCompactTarget - baseSampleOffset
        if dropCount >= Self.sampleRate * 15 {
            samples.removeFirst(dropCount)
            baseSampleOffset = safeCompactTarget
        }
    }

    private mutating func rebuildClauseStateAfterCommit(threshold: Float) {
        clauseSpeechStart = nil
        silenceStartSample = nil
        silenceFrames = 0
        for frame in frameHistory where frame.startSample >= committedSample {
            if frame.rms >= threshold {
                if clauseSpeechStart == nil { clauseSpeechStart = frame.startSample }
                silenceFrames = 0
                silenceStartSample = nil
            } else if clauseSpeechStart != nil {
                if silenceFrames == 0 { silenceStartSample = frame.startSample }
                silenceFrames += 1
            }
        }
    }

    private func slice(_ range: Range<Int>) -> [Float] {
        let lo = max(0, range.lowerBound - baseSampleOffset)
        let hi = min(samples.count, range.upperBound - baseSampleOffset)
        guard hi > lo else { return [] }
        return Array(samples[lo..<hi])
    }

    static func speechThreshold(noiseWindow: [Float], runningPeak: Float) -> Float {
        let floorEst = percentile15(noiseWindow)
        return min(Float(0.040), max(Float(0.012), max(floorEst * 1.8, min(Float(0.018), runningPeak * 0.08))))
    }

    private static func percentile15(_ values: [Float]) -> Float {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let index = min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.15))
        return sorted[index]
    }

    @inline(__always)
    private static func frameRMS(_ samples: [Float], start: Int, count: Int) -> Float {
        guard count > 0, start >= 0, start + count <= samples.count else { return 0 }
        return samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return 0 }
            var rms: Float = 0
            vDSP_rmsqv(base.advanced(by: start), 1, &rms, vDSP_Length(count))
            return rms
        }
    }
}

/// Joins decoded clauses cleanly across CJK and ASCII boundaries and builds short continuity prompts.
public enum ClauseStitcher {
    public static func join(_ clauses: [String]) -> String {
        var out = ""
        for raw in clauses {
            let part = collapseWhitespace(raw)
            guard !part.isEmpty else { continue }
            if out.isEmpty {
                out = part
                continue
            }
            if needsSpace(between: out, and: part) {
                out.append(" ")
            }
            out.append(part)
        }
        return out
    }

    public static func continuitySuffix(from stitched: String, maxChars: Int = 12) -> String {
        guard maxChars > 0 else { return "" }
        let trimmed = stitched.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return String(trimmed.suffix(maxChars)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func needsSpace(between left: String, and right: String) -> Bool {
        guard let last = left.unicodeScalars.last, let first = right.unicodeScalars.first else {
            return false
        }
        if isCJK(last) || isCJK(first) { return false }
        if isClosingASCIIPunctuation(first) { return false }
        return true
    }

    private static let cjkSymbolsAndPunctuation: ClosedRange<UInt32> = 0x3000...0x303F
    private static let hiragana: ClosedRange<UInt32> = 0x3040...0x309F
    private static let katakana: ClosedRange<UInt32> = 0x30A0...0x30FF
    private static let bopomofo: ClosedRange<UInt32> = 0x3100...0x312F
    private static let cjkUnifiedExtensionA: ClosedRange<UInt32> = 0x3400...0x4DBF
    private static let cjkUnifiedIdeographs: ClosedRange<UInt32> = 0x4E00...0x9FFF
    private static let hangulSyllables: ClosedRange<UInt32> = 0xAC00...0xD7AF
    private static let cjkCompatibilityIdeographs: ClosedRange<UInt32> = 0xF900...0xFAFF
    private static let halfwidthAndFullwidthForms: ClosedRange<UInt32> = 0xFF00...0xFFEF
    private static let cjkExtensionsBThroughF: ClosedRange<UInt32> = 0x20000...0x2FA1F

    private static let cjkUnicodeBlocks: [ClosedRange<UInt32>] = [
        cjkSymbolsAndPunctuation,
        hiragana,
        katakana,
        bopomofo,
        cjkUnifiedExtensionA,
        cjkUnifiedIdeographs,
        hangulSyllables,
        cjkCompatibilityIdeographs,
        halfwidthAndFullwidthForms,
        cjkExtensionsBThroughF,
    ]

    private static func isCJK(_ scalar: UnicodeScalar) -> Bool {
        let value = scalar.value
        return cjkUnicodeBlocks.contains { $0.contains(value) }
    }

    private static func isClosingASCIIPunctuation(_ scalar: UnicodeScalar) -> Bool {
        switch scalar {
        case ",", ".", "!", "?", ";", ":", ")", "]", "}": true
        default: false
        }
    }

    private static func collapseWhitespace(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count)
        var inSpace = false
        for ch in text {
            if ch.isWhitespace || ch.isNewline {
                if !out.isEmpty { inSpace = true }
            } else {
                if inSpace {
                    out.append(" ")
                    inSpace = false
                }
                out.append(ch)
            }
        }
        return out
    }
}
