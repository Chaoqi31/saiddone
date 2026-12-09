import Accelerate
import Darwin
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
    /// Early-exits on the first 30 ms window above the silence floor instead of scanning the entire recording.
    public var isEffectivelySilent: Bool {
        guard duration >= 0.15, !samples.isEmpty, sampleRate > 0 else { return true }
        let win = max(1, Int(sampleRate * 0.03))
        let floor: Float = 0.0005
        return samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return true }
            var i = 0
            while i < buf.count {
                let len = min(win, buf.count - i)
                if Self.windowRMS(base, start: i, count: len) >= floor {
                    return false
                }
                i += win
            }
            return true
        }
    }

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
            var first: Int
            if let threshold {
                cutoff = threshold
                first = 0
                while first < buf.count, rms(first) <= cutoff { first += win }
            } else if windowMs == 30 {
                // Single-pass leading scan: compute peak until saturation (>= 0.1) while tracking
                // both the first window above max cutoff (0.012) and the first above min cutoff (0.001).
                var peak: Float = 0
                var firstAboveMax = -1
                var firstAboveMin = -1
                var i = 0
                while i < buf.count {
                    let level = rms(i)
                    if level > peak { peak = level }
                    if firstAboveMin < 0 && level > 0.001 { firstAboveMin = i }
                    if firstAboveMax < 0 && level > 0.012 { firstAboveMax = i }
                    if peak >= 0.1 { break }
                    i += win
                }
                cutoff = min(0.012, max(0.001, peak * 0.12))
                if cutoff == 0.012 {
                    first = firstAboveMax >= 0 ? firstAboveMax : buf.count
                } else if firstAboveMin < 0 {
                    first = buf.count
                } else {
                    first = firstAboveMin
                    while first < buf.count, rms(first) <= cutoff { first += win }
                }
            } else {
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
                first = 0
                while first < buf.count, rms(first) <= cutoff { first += win }
            }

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

    @inline(__always)
    private static func windowRMS(_ base: UnsafePointer<Float>, start: Int, count: Int) -> Float {
        var rms: Float = 0
        vDSP_rmsqv(base.advanced(by: start), 1, &rms, vDSP_Length(count))
        return rms
    }

    /// Encode to a 16-bit PCM WAV (for cloud upload and saving to history).
    public func wavData() -> Data {
        let rate = UInt32(max(0, Int(sampleRate)))
        let bytesPerSample = 2
        let count = samples.count
        let dataSize = count * bytesPerSample
        let totalSize = 44 + dataSize

        // Allocate without zero-filling: header + every PCM sample are overwritten below.
        guard let rawPtr = Darwin.malloc(totalSize) else {
            return Data(count: totalSize)
        }
        let raw = UnsafeMutableRawBufferPointer(start: rawPtr, count: totalSize)

        func writeASCII(_ s: StaticString, at offset: Int) {
            s.withUTF8Buffer { buf in
                rawPtr.advanced(by: offset).copyMemory(from: buf.baseAddress!, byteCount: buf.count)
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

        let pcmDst = rawPtr.advanced(by: 44).assumingMemoryBound(to: Int16.self)
        samples.withUnsafeBufferPointer { src in
            guard let srcBase = src.baseAddress, count > 0 else { return }
            let chunkSize = 4096
            var scratch = [Float](repeating: 0, count: min(count, chunkSize))
            var lo: Float = -1
            var hi: Float = 1
            var scale: Float = 32767
            var offset = 0
            scratch.withUnsafeMutableBufferPointer { scratchBuf in
                guard let tmp = scratchBuf.baseAddress else { return }
                while offset < count {
                    let n = min(chunkSize, count - offset)
                    let vn = vDSP_Length(n)
                    let chunkSrc = srcBase.advanced(by: offset)
                    // Fast NaN detection via vector sum: IEEE 754 guarantees NaN propagates to the sum.
                    var sum: Float = 0
                    vDSP_sve(chunkSrc, 1, &sum, vn)
                    if sum.isNaN {
                        for k in 0..<n {
                            let s = chunkSrc[k]
                            tmp[k] = s.isNaN ? 0 : max(-1, min(1, s)) * 32767
                        }
                    } else {
                        vDSP_vclip(chunkSrc, 1, &lo, &hi, tmp, 1, vn)
                        vDSP_vsmul(tmp, 1, &scale, tmp, 1, vn)
                    }
                    let chunkDst = pcmDst.advanced(by: offset)
                    vDSP_vfix16(tmp, 1, chunkDst, 1, vn)
                    #if _endian(big)
                    for k in 0..<n { chunkDst[k] = chunkDst[k].littleEndian }
                    #endif
                    offset += n
                }
            }
        }
        return Data(bytesNoCopy: rawPtr, count: totalSize, deallocator: .free)
    }
}

extension Duration {
    public var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
