import AVFoundation
import Testing

/// A tap handler passed as a closure literal inherits MainActor isolation from the enclosing method, but
/// AVAudioEngine delivers taps on its own queue: the runtime executor assert then traps on the first buffer.
/// This crashed every real recording until the handler became a method reference (Recorder.install). The same
/// shape runs here against a source node, which needs no microphone, and fails loudly if the pattern regresses.
@MainActor
struct TapIsolationTests {
    @Test func aTapHandlerThatNeverTouchesTheMainActorSurvivesDelivery() async throws {
        let engine = AVAudioEngine()
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let source = AVAudioSourceNode(renderBlock: silence)
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: format)
        let sink = TapCount()
        // A method reference, exactly as Recorder installs it: no closure literal in an isolated context.
        source.installTap(onBus: 0, bufferSize: 2048, format: format, block: sink.tap)
        engine.prepare()
        try engine.start()
        defer { engine.stop() }

        try await Task.sleep(for: .seconds(1))
        #expect(sink.total > 0, "the tap never delivered a buffer, so this test guarded nothing")
    }
}

private func silence(_: UnsafeMutablePointer<ObjCBool>, _: UnsafePointer<AudioTimeStamp>, frameCount: AUAudioFrameCount,
                     _ list: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
    if let data = list.pointee.mBuffers.mData { memset(data, 0, Int(frameCount) * MemoryLayout<Float>.size) }
    return noErr
}

private final class TapCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var total: Int { lock.withLock { count } }
    func tap(_ buffer: AVAudioPCMBuffer, _ time: AVAudioTime) { lock.withLock { count += 1 } }
}
