import Foundation
import Testing
@testable import SaidDoneCore

struct AudioTests {
    @Test func wavDataHeaderAndSize() {
        let a = AudioSamples(samples: [0, 0.5, -0.5, 1, -1, 2, -2, .nan], sampleRate: 16000)
        let d = a.wavData()
        #expect(d.count == (44 + 8 * 2))  // 44-byte header + 8 × Int16
        #expect((String(data: d.prefix(4), encoding: .ascii)) == "RIFF")
        #expect((String(data: d.subdata(in: 8..<12), encoding: .ascii)) == "WAVE")
        #expect((String(data: d.subdata(in: 36..<40), encoding: .ascii)) == "data")
        func readU32(_ offset: Int) -> UInt32 {
            d.subdata(in: offset..<(offset + 4)).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        }
        func readI16(_ offset: Int) -> Int16 {
            d.subdata(in: offset..<(offset + 2)).withUnsafeBytes { $0.load(as: Int16.self).littleEndian }
        }
        #expect(readU32(4) == UInt32(36 + 8 * 2))
        #expect(readU32(24) == 16_000)
        #expect(readU32(28) == 32_000)
        #expect(readU32(40) == UInt32(8 * 2))
        let encoded = (0..<8).map { readI16(44 + $0 * 2) }
        #expect(encoded == [0, 16383, -16383, 32767, -32767, 32767, -32767, 0])
    }

    @Test func durationAndSilence() {
        #expect(abs(AudioSamples(samples: [Float](repeating: 0, count: 16000)).duration - 1) < 0.001)
        #expect(AudioSamples(samples: [Float](repeating: 0, count: 16000)).isEffectivelySilent, "digital silence")
        #expect(AudioSamples(samples: [Float](repeating: 0.3, count: 1600)).isEffectivelySilent, "0.1 s tap")
        #expect(!AudioSamples(samples: [Float](repeating: 0.3, count: 8000)).isEffectivelySilent)
    }

    @Test func trimsLeadingTrailingSilence() {
        var s = [Float](repeating: 0, count: 16_000)      // 1s silence
        s += [Float](repeating: 0.5, count: 8_000)        // 0.5s speech
        s += [Float](repeating: 0, count: 16_000)         // 1s silence
        let trimmed = AudioSamples(samples: s, sampleRate: 16_000).trimmedSilence()
        #expect(trimmed.duration < 1.0)
        #expect(trimmed.duration > 0.4)
    }

    @Test func adaptiveTrimmingHandlesQuietSpeechAndExplicitOverrides() {
        var quiet = [Float](repeating: 0.0002, count: 16_000)  // 1s quiet room noise
        quiet += [Float](repeating: 0.008, count: 8_000)       // 0.5s soft voice (< old 0.012 cutoff)
        quiet += [Float](repeating: 0.0002, count: 16_000)     // 1s trailing noise
        let audio = AudioSamples(samples: quiet, sampleRate: 16_000)
        let adaptive = audio.trimmedSilence()
        #expect(adaptive.duration < 1.0)
        #expect(adaptive.duration > 0.4)
        // Explicit threshold higher than the speech leaves the buffer untouched.
        #expect(audio.trimmedSilence(threshold: 0.02).samples.count == quiet.count)
    }

    @Test func trimsTrailingSilenceAfterSingleShortBurst() {
        var burst = [Float](repeating: 0, count: 16_000)   // 1s silence
        burst += [Float](repeating: 0.3, count: 480)       // single 30ms window
        burst += [Float](repeating: 0, count: 16_000)      // 1s silence
        let trimmed = AudioSamples(samples: burst, sampleRate: 16_000).trimmedSilence()
        #expect(trimmed.duration < 0.5)
    }

    @Test func allSilenceUntouched() {
        let a = AudioSamples(samples: [Float](repeating: 0, count: 1000), sampleRate: 16_000)
        #expect((a.trimmedSilence().samples.count) == 1000)
    }

    @Test func peakRMSUsesWindowedMaxNotWholeBufferAverage() {
        var s = [Float](repeating: 0, count: 16_000)      // 1s silence
        s += [Float](repeating: 0.05, count: 800)         // 50ms quiet speech
        s += [Float](repeating: 0, count: 16_000)
        let peak = AudioSamples(samples: s, sampleRate: 16_000).peakRMS
        #expect(peak > 0.04)
        #expect(peak < 0.06)
    }
}
