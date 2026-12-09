import Foundation
import Testing
@testable import SaidDoneCore

struct AudioTests {
    @Test func wavDataHeaderAndSize() {
        let a = AudioSamples(samples: [0, 0.5, -0.5, 1, -1, 2, -2, .nan], sampleRate: 16000)
        let d = a.wavData()
        #expect(d.count == (44 + 8 * 2))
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

        // Multi-chunk WAV (>4096 samples) with NaN in second chunk matches scalar reference bit-for-bit.
        var multi = (0..<5003).map { Float(sin(Double($0) * 0.1)) * 1.2 }
        multi[4200] = .nan
        let multiWav = AudioSamples(samples: multi, sampleRate: 16_000).wavData()
        #expect(multiWav.count == 44 + multi.count * 2)
        for i in [0, 100, 4095, 4096, 4200, 5002] {
            let s = multi[i]
            let expected = Int16((s.isNaN ? 0 : max(-1, min(1, s))) * 32767)
            let actual = multiWav.subdata(in: (44 + i * 2)..<(46 + i * 2)).withUnsafeBytes { $0.load(as: Int16.self).littleEndian }
            #expect(actual == expected)
        }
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
        var quiet = [Float](repeating: 0.0002, count: 16_000)
        quiet += [Float](repeating: 0.008, count: 8_000)
        quiet += [Float](repeating: 0.0002, count: 16_000)
        let audio = AudioSamples(samples: quiet, sampleRate: 16_000)
        let adaptive = audio.trimmedSilence()
        #expect(adaptive.duration < 1.0)
        #expect(adaptive.duration > 0.4)
        #expect(audio.trimmedSilence(threshold: 0.02).samples.count == quiet.count)
    }

    @Test func trimsTrailingSilenceAfterSingleShortBurst() {
        var burst = [Float](repeating: 0, count: 16_000)
        burst += [Float](repeating: 0.3, count: 480)
        burst += [Float](repeating: 0, count: 16_000)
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
