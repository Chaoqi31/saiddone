import AVFoundation
import Foundation
import os
@testable import SaidDoneApp

final class TestRecorderBackend: RecorderBackend, @unchecked Sendable {
    struct StartCall: Sendable {
        let generation: Int
        let keep: Bool
        let capture: Capture
        let onCaptureLost: @Sendable (Int) -> Void
        let continuation: CheckedContinuation<BackendStartOutcome, Never>
    }

    private struct State {
        var startCalls = 0
        var cancelledUpTo = 0
        var pendingStarts: [StartCall] = []
        var stoppedGenerations: [Int] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var startCallCount: Int { state.withLock { $0.startCalls } }
    var pendingCount: Int { state.withLock { $0.pendingStarts.count } }

    func cancelUpTo(_ generation: Int) {
        state.withLock { $0.cancelledUpTo = max($0.cancelledUpTo, generation) }
    }

    func start(generation: Int, device: String?, bluetooth: Bool, keep: Bool, capture: Capture,
               onCaptureLost: @escaping @Sendable (Int) -> Void) async -> BackendStartOutcome {
        await withCheckedContinuation { continuation in
            state.withLock {
                $0.startCalls += 1
                $0.pendingStarts.append(StartCall(
                    generation: generation,
                    keep: keep,
                    capture: capture,
                    onCaptureLost: onCaptureLost,
                    continuation: continuation
                ))
            }
        }
    }

    func stop(generation: Int) {
        state.withLock {
            $0.cancelledUpTo = max($0.cancelledUpTo, generation)
            $0.stoppedGenerations.append(generation)
        }
    }

    @discardableResult
    func resolveNext(with outcome: BackendStartOutcome) -> StartCall? {
        let call = state.withLock { state -> StartCall? in
            guard !state.pendingStarts.isEmpty else { return nil }
            return state.pendingStarts.removeFirst()
        }
        call?.continuation.resume(returning: outcome)
        return call
    }
}

func makeSpeechBuffer(seconds: Double = 1.0, offset: Int = 0, amplitude: Float = 0.4) -> AVAudioPCMBuffer {
    let count = AVAudioFrameCount(seconds * 16_000)
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count)!
    buffer.frameLength = count
    if let ptr = buffer.floatChannelData?[0] {
        for i in 0..<Int(count) {
            ptr[i] = Float(sin(Double(offset + i) * 0.05)) * amplitude
        }
    }
    return buffer
}

func appendSpeech(to capture: Capture, seconds: Double = 1.0, chunkFrames: Int? = nil, amplitude: Float = 0.4) {
    let total = Int(seconds * 16_000)
    let step = chunkFrames ?? total
    var offset = 0
    while offset < total {
        let count = min(step, total - offset)
        capture.append(makeSpeechBuffer(seconds: Double(count) / 16_000.0, offset: offset, amplitude: amplitude))
        offset += count
    }
}

@MainActor
func waitUntil(timeoutMs: Int = 2_000, _ condition: @MainActor () async -> Bool) async {
    let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
}
