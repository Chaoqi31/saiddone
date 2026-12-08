import Accelerate
import Foundation

/// Mono PCM audio at a known sample rate. Speech engines expect 16 kHz mono float in [-1, 1].
public struct AudioSamples: Sendable {
    public static let targetSampleRate: Double = 16_000

    public var samples: [Float]
    public var sampleRate: Double

    public init(samples: [Float], sampleRate: Double = AudioSamples.targetSampleRate) {
        self.samples = samples
        self.sampleRate = sampleRate
    }

    /// Duration in seconds.
    public var duration: Double {
        sampleRate > 0 ? Double(samples.count) / sampleRate : 0
    }

    public var length: Duration { .seconds(duration) }

    /// Too short or too quiet to contain speech (an accidental tap, a muted or disconnected mic): never a job.
    public var isEffectivelySilent: Bool { duration < 0.15 || peakRMS < 0.0005 }

    /// Peak RMS level (0…1) across 30 ms windows — detects quiet speech better than a whole-buffer average.
    public var peakRMS: Float {
        guard !samples.isEmpty, sampleRate > 0 else { return 0 }
        let win = max(1, Int(sampleRate * 0.03))
        return samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return 0 }
            var peak: Float = 0
            var i = 0
            while i < buf.count {
                let len = min(win, buf.count - i)
                peak = max(peak, Self.windowRMS(base, start: i, count: len))
                i += win
            }
            return peak
        }
    }

    /// Trim leading/trailing silence (with a small pad). Whisper hallucinates subtitle outros
    /// ("谢谢大家"…) on trailing silence, so cutting it removes the root cause + speeds ASR.
    /// When `threshold` is nil, adapts to the recording's peak level so quiet speech is trimmed without clipping.
    public func trimmedSilence(threshold: Float? = nil, windowMs: Double = 30, padMs: Double = 120) -> AudioSamples {
        guard !samples.isEmpty, sampleRate > 0 else { return self }
        let win = max(1, Int(sampleRate * windowMs / 1000))
        return samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return self }
            func rms(_ start: Int) -> Float {
                let len = min(win, buf.count - start)
                guard len > 0 else { return 0 }
                return Self.windowRMS(base, start: start, count: len)
            }
            let cutoff: Float
            if let threshold {
                cutoff = threshold
            } else {
                // min(0.012, max(0.001, peakRMS * 0.12)) saturates at 0.012 as soon as any window hits 0.10 RMS.
                let peakWin = max(1, Int(sampleRate * 0.03))
                var peak: Float = 0
                var i = 0
                while i < buf.count {
                    let len = min(peakWin, buf.count - i)
                    peak = max(peak, Self.windowRMS(base, start: i, count: len))
                    if peak >= 0.1 { break }
                    i += peakWin
                }
                cutoff = min(0.012, max(0.001, peak * 0.12))
            }
            var first = 0
            while first < buf.count, rms(first) <= cutoff { first += win }
            guard first < buf.count else { return self }   // all silence -> leave untouched
            var last = min(buf.count, first + win)
            var j = buf.count - win
            while j > first {
                if rms(j) > cutoff { last = min(buf.count, j + win); break }
                j -= win
            }
            let pad = Int(sampleRate * padMs / 1000)
            let lo = max(0, first - pad), hi = min(buf.count, last + pad)
            guard lo < hi else { return self }
            if lo == 0 && hi == buf.count { return self }
            return AudioSamples(samples: Array(samples[lo..<hi]), sampleRate: sampleRate)
        }
    }

    private static func windowRMS(_ base: UnsafePointer<Float>, start: Int, count: Int) -> Float {
        var rms: Float = 0
        vDSP_rmsqv(base.advanced(by: start), 1, &rms, vDSP_Length(count))
        return rms
    }

    /// Encode to a 16-bit PCM WAV (for cloud upload and saving to history).
    public func wavData() -> Data {
        let rate = UInt32(max(0, Int(sampleRate)))
        let bytesPerSample = 2
        let dataSize = samples.count * bytesPerSample
        var data = Data(count: 44 + dataSize)
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            func writeASCII(_ s: StaticString, at offset: Int) {
                s.withUTF8Buffer { buf in
                    base.advanced(by: offset).copyMemory(from: buf.baseAddress!, byteCount: buf.count)
                }
            }
            writeASCII("RIFF", at: 0)
            raw.storeBytes(of: UInt32(36 + dataSize).littleEndian, toByteOffset: 4, as: UInt32.self)
            writeASCII("WAVE", at: 8)
            writeASCII("fmt ", at: 12)
            raw.storeBytes(of: UInt32(16).littleEndian, toByteOffset: 16, as: UInt32.self)
            raw.storeBytes(of: UInt16(1).littleEndian, toByteOffset: 20, as: UInt16.self)
            raw.storeBytes(of: UInt16(1).littleEndian, toByteOffset: 22, as: UInt16.self)
            raw.storeBytes(of: rate.littleEndian, toByteOffset: 24, as: UInt32.self)
            raw.storeBytes(of: (rate * UInt32(bytesPerSample)).littleEndian, toByteOffset: 28, as: UInt32.self)
            raw.storeBytes(of: UInt16(bytesPerSample).littleEndian, toByteOffset: 32, as: UInt16.self)
            raw.storeBytes(of: UInt16(16).littleEndian, toByteOffset: 34, as: UInt16.self)
            writeASCII("data", at: 36)
            raw.storeBytes(of: UInt32(dataSize).littleEndian, toByteOffset: 40, as: UInt32.self)

            samples.withUnsafeBufferPointer { src in
                for i in 0..<src.count {
                    let s = src[i]
                    let clamped: Float = s.isNaN ? 0 : max(-1, min(1, s))
                    raw.storeBytes(of: Int16(clamped * 32767).littleEndian, toByteOffset: 44 + i * 2, as: Int16.self)
                }
            }
        }
        return data
    }
}

extension Duration {
    public var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
