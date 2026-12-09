import AudioToolbox
import AVFoundation
import SaidDoneCore

public enum AudioCodec {
    public enum Failure: Error { case unreadable, encoderUnavailable }

    /// AAC in an M4A container at the recording's rate, about 32 kbps: an eighth the size of 16-bit WAV.
    /// Encodes directly in memory via AudioToolbox callbacks (no temp-file roundtrip or PCM buffer copy).
    public static func m4a(_ audio: AudioSamples) throws -> Data {
        guard audio.sampleRate > 0 else { throw Failure.encoderUnavailable }
        let mem = MemoryAudioBuffer(initialCapacity: max(8_192, Int(audio.duration * 5_000)))
        let clientData = Unmanaged.passUnretained(mem).toOpaque()

        var outDesc = AudioStreamBasicDescription(
            mSampleRate: audio.sampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var audioFileID: AudioFileID?
        let initStatus = AudioFileInitializeWithCallbacks(
            clientData,
            memoryAudioReadProc,
            memoryAudioWriteProc,
            memoryAudioGetSizeProc,
            memoryAudioSetSizeProc,
            kAudioFileM4AType,
            &outDesc,
            AudioFileFlags(rawValue: 0),
            &audioFileID
        )
        guard initStatus == noErr, let audioFileID else {
            throw Failure.encoderUnavailable
        }
        var audioFileClosed = false
        defer {
            if !audioFileClosed { AudioFileClose(audioFileID) }
        }

        var extFileID: ExtAudioFileRef?
        let wrapStatus = ExtAudioFileWrapAudioFileID(audioFileID, true, &extFileID)
        guard wrapStatus == noErr, let extFileID else {
            throw Failure.encoderUnavailable
        }

        var clientDesc = AudioStreamBasicDescription(
            mSampleRate: audio.sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let fmtStatus = ExtAudioFileSetProperty(
            extFileID,
            kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
            &clientDesc
        )
        guard fmtStatus == noErr else {
            ExtAudioFileDispose(extFileID)
            throw Failure.encoderUnavailable
        }

        // Configure 32 kbps AAC bitrate and low-latency speech quality (avoids expensive music psychoacoustics).
        var converter: AudioConverterRef?
        var converterSize = UInt32(MemoryLayout<AudioConverterRef?>.size)
        if ExtAudioFileGetProperty(extFileID, kExtAudioFileProperty_AudioConverter, &converterSize, &converter) == noErr,
           let converter {
            var bitRate: UInt32 = 32_000
            _ = AudioConverterSetProperty(converter, kAudioConverterEncodeBitRate,
                                          UInt32(MemoryLayout<UInt32>.size), &bitRate)
            var quality = UInt32(kAudioConverterQuality_Min)
            _ = AudioConverterSetProperty(converter, kAudioConverterCodecQuality,
                                          UInt32(MemoryLayout<UInt32>.size), &quality)
            // Inform ExtAudioFile that converter config changed (nil CFArray pointer per AudioToolbox contract).
            var nullConfig: UnsafeRawPointer? = nil
            _ = ExtAudioFileSetProperty(extFileID, kExtAudioFileProperty_ConverterConfig,
                                        UInt32(MemoryLayout<UnsafeRawPointer?>.size), &nullConfig)
        }

        let writeStatus: OSStatus = audio.samples.withUnsafeBufferPointer { buf in
            guard !buf.isEmpty, let base = buf.baseAddress else { return noErr }
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: UInt32(buf.count * MemoryLayout<Float>.size),
                    mData: UnsafeMutableRawPointer(mutating: base)
                )
            )
            return ExtAudioFileWrite(extFileID, UInt32(buf.count), &abl)
        }
        let disposeStatus = ExtAudioFileDispose(extFileID)
        let closeStatus = AudioFileClose(audioFileID)
        audioFileClosed = true
        guard writeStatus == noErr, disposeStatus == noErr, closeStatus == noErr else {
            throw Failure.encoderUnavailable
        }
        return mem.data
    }

    public static func write(_ audio: AudioSamples, to url: URL) throws {
        try m4a(audio).write(to: url, options: .atomic)
    }

    /// Any file AVFoundation can read (m4a, wav, aiff, mp3), as 16 kHz mono.
    public static func read(_ url: URL) throws -> AudioSamples {
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0 else { return AudioSamples(samples: []) }
        guard let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              let resampler = Resampler(from: file.processingFormat)
        else { throw Failure.unreadable }
        try file.read(into: input)
        return AudioSamples(samples: resampler.convert(input, last: true))
    }
}

/// Converts PCM buffers of any rate and channel layout to 16 kHz mono float samples, one buffer at a time.
public final class Resampler {
    private let converter: AVAudioConverter
    private let target: AVAudioFormat
    private var scratchOutput: AVAudioPCMBuffer?
    private let pending = Pending()

    public init?(from source: AVAudioFormat) {
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: AudioSamples.targetSampleRate,
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source, to: target)
        else { return nil }
        converter.downmix = true
        self.converter = converter
        self.target = target
    }

    /// `last` flushes the converter; the resampler is spent afterwards.
    public func convert(_ buffer: AVAudioPCMBuffer, last: Bool = false) -> [Float] {
        var result: [Float] = []
        convert(buffer, last: last) { ptr in
            result = Array(ptr)
        }
        return result
    }

    /// Zero-copy conversion into a reusable scratch buffer, handing the resampled samples to `consume`.
    public func convert(_ buffer: AVAudioPCMBuffer, last: Bool = false, consume: (UnsafeBufferPointer<Float>) -> Void) {
        let ratio = target.sampleRate / buffer.format.sampleRate
        let needed = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        let output: AVAudioPCMBuffer
        if let existing = scratchOutput, existing.frameCapacity >= needed {
            existing.frameLength = 0
            output = existing
        } else {
            guard let created = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: needed) else { return }
            scratchOutput = created
            output = created
        }
        pending.arm(buffer)
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { [pending] _, state in
            guard let next = pending.take() else {
                state.pointee = last ? .endOfStream : .noDataNow
                return nil
            }
            state.pointee = .haveData
            return next
        }
        pending.clear()
        guard status != .error, output.frameLength > 0, let channel = output.floatChannelData?[0] else { return }
        consume(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
    }

    /// Hands the converter its input once. The converter calls its input block synchronously inside `convert`, so the
    /// buffer is never actually shared across threads.
    private final class Pending: @unchecked Sendable {
        private var buffer: AVAudioPCMBuffer?
        func arm(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
        func clear() { self.buffer = nil }
        func take() -> AVAudioPCMBuffer? {
            defer { buffer = nil }
            return buffer
        }
    }
}

// MARK: - In-Memory AudioFile Callbacks

private final class MemoryAudioBuffer {
    var data: Data

    init(initialCapacity: Int) {
        self.data = Data()
        self.data.reserveCapacity(initialCapacity)
    }
}

private func memoryAudioReadProc(
    _ clientData: UnsafeMutableRawPointer,
    _ inPosition: Int64,
    _ requestCount: UInt32,
    _ buffer: UnsafeMutableRawPointer,
    _ actualCount: UnsafeMutablePointer<UInt32>
) -> OSStatus {
    let mem = Unmanaged<MemoryAudioBuffer>.fromOpaque(clientData).takeUnretainedValue()
    let pos = Int(inPosition)
    guard pos >= 0 else { return kAudioFilePositionError }
    let available = max(0, mem.data.count - pos)
    let toRead = min(Int(requestCount), available)
    if toRead > 0 {
        mem.data.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                buffer.copyMemory(from: base.advanced(by: pos), byteCount: toRead)
            }
        }
    }
    actualCount.pointee = UInt32(toRead)
    return noErr
}

private func memoryAudioWriteProc(
    _ clientData: UnsafeMutableRawPointer,
    _ inPosition: Int64,
    _ requestCount: UInt32,
    _ buffer: UnsafeRawPointer,
    _ actualCount: UnsafeMutablePointer<UInt32>
) -> OSStatus {
    let mem = Unmanaged<MemoryAudioBuffer>.fromOpaque(clientData).takeUnretainedValue()
    let pos = Int(inPosition)
    let count = Int(requestCount)
    guard pos >= 0, count >= 0 else { return kAudioFilePositionError }
    let end = pos + count
    if end > mem.data.count {
        if pos == mem.data.count {
            mem.data.append(buffer.assumingMemoryBound(to: UInt8.self), count: count)
            actualCount.pointee = requestCount
            return noErr
        }
        mem.data.count = end
    }
    if count > 0 {
        mem.data.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress {
                base.advanced(by: pos).copyMemory(from: buffer, byteCount: count)
            }
        }
    }
    actualCount.pointee = requestCount
    return noErr
}

private func memoryAudioGetSizeProc(_ clientData: UnsafeMutableRawPointer) -> Int64 {
    let mem = Unmanaged<MemoryAudioBuffer>.fromOpaque(clientData).takeUnretainedValue()
    return Int64(mem.data.count)
}

private func memoryAudioSetSizeProc(_ clientData: UnsafeMutableRawPointer, _ inSize: Int64) -> OSStatus {
    guard inSize >= 0 else { return kAudioFilePositionError }
    let mem = Unmanaged<MemoryAudioBuffer>.fromOpaque(clientData).takeUnretainedValue()
    mem.data.count = Int(inSize)
    return noErr
}
