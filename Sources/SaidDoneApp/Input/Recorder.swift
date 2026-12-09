import Accelerate
import AVFoundation
import CoreAudio
import Observation
import os
import SaidDoneCore
import SaidDoneEngines

enum CaptureError: Error, Equatable, Sendable {
    case notAuthorized
    case noInputDevice
    case engineFailed
}

enum BackendStartOutcome: Equatable, Sendable {
    case started
    case superseded
    case failed(CaptureError)
}

protocol RecorderBackend: AnyObject, Sendable {
    func cancelUpTo(_ generation: Int)
    func start(generation: Int, device: String?, bluetooth: Bool, keep: Bool, capture: Capture,
               onCaptureLost: @escaping @Sendable (Int) -> Void) async -> BackendStartOutcome
    func stop(generation: Int)
}

/// Microphone capture at 16 kHz mono, the input device list, and the live level for the voice bar and the settings
/// meter. Stops only when told to: there is no silence auto-stop.
@MainActor @Observable
final class Recorder {
    enum State: Equatable, Sendable {
        enum Purpose: Equatable, Sendable {
            case recording
            case metering
        }

        case idle
        case starting(Purpose)
        case recording
        case metering
    }

    private(set) var state: State = .idle
    private(set) var devices: [InputDevice] = []
    private(set) var systemDefault: String?
    /// Recent input levels, 0…1, newest last. The voice bar draws them as bars.
    private(set) var levels: [Float] = Array(repeating: 0, count: 32)
    var isRecording: Bool { state == .recording }
    var isMetering: Bool { state == .metering }

    /// Fires when a route change kills the input mid-recording and it cannot be restarted (the microphone
    /// disappeared). The recording then ends with whatever was captured, instead of silently keeping a dead
    /// tap until the user stops it.
    var onCaptureLost: (() -> Void)?

    @ObservationIgnored private let backend: any RecorderBackend
    @ObservationIgnored private let isAuthorized: @MainActor () -> Bool
    @ObservationIgnored private var deviceListener: DeviceListener?
    @ObservationIgnored private var capture: Capture?
    @ObservationIgnored private var meterTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    convenience init() {
        self.init(
            backend: AudioEngineController(),
            isAuthorized: { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized },
            observeDevices: true
        )
    }

    init(backend: any RecorderBackend, isAuthorized: @escaping @MainActor () -> Bool, observeDevices: Bool = false) {
        self.backend = backend
        self.isAuthorized = isAuthorized
        if observeDevices {
            devices = Self.inputDevices()
            systemDefault = Self.defaultInputUID()
            deviceListener = DeviceListener { [weak self] in
                Task { @MainActor in self?.refreshDevices() }
            }
        }
    }

    deinit {
        backend.stop(generation: Int.max)
    }

    private var ownsRecording: Bool {
        state == .recording || state == .starting(.recording)
    }

    /// Starts recording from the chosen microphone. Returns whether the choice had to be substituted because the
    /// chosen device is not connected. The engine comes up off the main thread, so a Bluetooth headset cannot
    /// freeze the app while Core Audio renegotiates.
    @discardableResult
    func start(_ choice: MicrophoneChoice,
               onSamples: (@Sendable ([Float]) -> Void)? = nil) async throws(CaptureError) -> Bool {
        meterTask?.cancel()
        meterTask = nil
        let targetGeneration = beginTransition(for: .recording)
        let substituted = try await listen(choice, keep: true, generation: targetGeneration, onSamples: onSamples)
        guard generation == targetGeneration, state == .starting(.recording) else { return substituted }
        state = .recording
        return substituted
    }

    func stop() -> AudioSamples {
        let samples = capture?.take() ?? []
        stopEngine()
        return AudioSamples(samples: samples)
    }

    func discard() { stopEngine() }

    func startMeter(_ choice: MicrophoneChoice) {
        guard !ownsRecording else { return }
        meterTask?.cancel()
        meterTask = Task { await runMeter(choice) }
    }

    private func runMeter(_ choice: MicrophoneChoice) async {
        guard !Task.isCancelled, !ownsRecording else { return }
        let targetGeneration = beginTransition(for: .metering)
        do {
            _ = try await listen(choice, keep: false, generation: targetGeneration)
            guard !Task.isCancelled, generation == targetGeneration, state == .starting(.metering) else { return }
            state = .metering
        } catch {
            if generation == targetGeneration {
                state = .idle
                capture = nil
            }
            log.error("recorder: meter failed: \(String(describing: error), privacy: .public)")
        }
    }

    func stopMeter() {
        meterTask?.cancel()
        meterTask = nil
        guard state == .metering || state == .starting(.metering) else { return }
        stopEngine()
    }

    // MARK: - Engine

    private func beginTransition(for purpose: State.Purpose) -> Int {
        let previous = generation
        generation &+= 1
        backend.cancelUpTo(previous)
        capture = nil
        state = .starting(purpose)
        levels = Array(repeating: 0, count: levels.count)
        return generation
    }

    private func listen(_ choice: MicrophoneChoice, keep: Bool, generation targetGeneration: Int,
                        onSamples: (@Sendable ([Float]) -> Void)? = nil) async throws(CaptureError) -> Bool {
        guard isAuthorized() else {
            if generation == targetGeneration {
                state = .idle
            }
            throw .notAuthorized
        }
        if deviceListener != nil { refreshDevices() }
        let resolution = choice.resolve(devices, systemDefault: systemDefault)
        let capture = Capture(keep: keep, onSamples: onSamples) { [weak self] level in
            Task { @MainActor in self?.push(level, for: targetGeneration) }
        }
        self.capture = capture
        let device = resolution.uid
        let bluetooth = devices.first(where: { $0.id == device })?.transport == .bluetooth
        let outcome = await backend.start(
            generation: targetGeneration,
            device: device,
            bluetooth: bluetooth,
            keep: keep,
            capture: capture
        ) { [weak self] lostGeneration in
            Task { @MainActor in self?.handleCaptureLost(for: lostGeneration) }
        }
        guard generation == targetGeneration else {
            return resolution.substituted
        }
        switch outcome {
        case .started:
            return resolution.substituted
        case .superseded:
            if generation == targetGeneration {
                self.capture = nil
                state = .idle
            }
            return resolution.substituted
        case let .failed(error):
            self.capture = nil
            state = .idle
            throw error
        }
    }

    private func handleCaptureLost(for lostGeneration: Int) {
        guard generation == lostGeneration, state == .recording else { return }
        // Tear down the dead engine while preserving `capture` so `Dictation.end()` calling `stop()`
        // harvests every recorded sample instead of dropping speech on mic disconnect.
        stopEngine(clearCapture: false)
        onCaptureLost?()
    }

    private func stopEngine(clearCapture: Bool = true) {
        let stopUpTo = generation
        generation &+= 1
        state = .idle
        if clearCapture { capture = nil }
        levels = Array(repeating: 0, count: levels.count)
        backend.stop(generation: stopUpTo)
    }

    private func push(_ level: Float, for targetGeneration: Int) {
        guard generation == targetGeneration, state == .recording || state == .metering else { return }
        levels.removeFirst()
        levels.append(level)
    }

    // MARK: - Devices

    private func refreshDevices() {
        devices = Self.inputDevices()
        systemDefault = Self.defaultInputUID()
    }

    private static func inputDevices() -> [InputDevice] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            guard inputChannels(id) > 0, let uid = string(id, kAudioDevicePropertyDeviceUID),
                  let name = string(id, kAudioObjectPropertyName) else { return nil }
            let transport: InputDevice.Transport = switch uint32(id, kAudioDevicePropertyTransportType) {
            case kAudioDeviceTransportTypeBuiltIn: .builtIn
            case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: .bluetooth
            case kAudioDeviceTransportTypeUSB: .usb
            default: .other
            }
            return InputDevice(id: uid, name: name, transport: transport)
        }
    }

    private static func defaultInputUID() -> String? {
        let device = uint32(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice)
        return device == 0 ? nil : string(device, kAudioDevicePropertyDeviceUID)
    }

    nonisolated static func deviceID(uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return nil }
        return ids.first { string($0, kAudioDevicePropertyDeviceUID) == uid }
    }

    private static func inputChannels(_ id: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                                 mScope: kAudioObjectPropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
            .reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    nonisolated static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    nonisolated static func uint32(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32 {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value)
        return value
    }
}

private final class DeviceListener: @unchecked Sendable {
    private let block: AudioObjectPropertyListenerBlock

    init(_ onChange: @escaping @Sendable () -> Void) {
        let listener: AudioObjectPropertyListenerBlock = { _, _ in onChange() }
        self.block = listener
        let system = AudioObjectID(kAudioObjectSystemObject)
        var devicesAddress = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                        mScope: kAudioObjectPropertyScopeGlobal,
                                                        mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(system, &devicesAddress, .main, listener)
        var defaultAddress = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                        mScope: kAudioObjectPropertyScopeGlobal,
                                                        mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(system, &defaultAddress, .main, listener)
    }

    deinit {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var devicesAddress = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                        mScope: kAudioObjectPropertyScopeGlobal,
                                                        mElement: kAudioObjectPropertyElementMain)
        AudioObjectRemovePropertyListenerBlock(system, &devicesAddress, .main, block)
        var defaultAddress = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                        mScope: kAudioObjectPropertyScopeGlobal,
                                                        mElement: kAudioObjectPropertyElementMain)
        AudioObjectRemovePropertyListenerBlock(system, &defaultAddress, .main, block)
    }
}

private final class AudioEngineController: RecorderBackend, @unchecked Sendable {
    /// Every engine mutation goes here. `inputNode` on AirPods waits for a main-thread audio callback; calling it
    /// on the main thread deadlocks the whole app, including launch.
    private let queue = DispatchQueue(label: "com.saiddone.recorder.audio", qos: .userInitiated)
    private let cancelledUpTo = OSAllocatedUnfairLock(initialState: 0)

    private var engine: AVAudioEngine?
    private var capture: Capture?
    private var routeObserver: NSObjectProtocol?
    private var routeRetryWork: DispatchWorkItem?
    private var activeGeneration = 0
    private var isRecordingSession = false
    private var onCaptureLost: (@Sendable (Int) -> Void)?

    /// Opening AirPods switches them into the call profile. For a few hundred milliseconds the input reports 0 Hz;
    /// retrying on backoff avoids treating route negotiation as a vanished microphone.
    private static let routeRetryDelays: [DispatchTimeInterval] = [
        .milliseconds(40), .milliseconds(120), .milliseconds(250), .milliseconds(500),
    ]

    func cancelUpTo(_ generation: Int) {
        cancelledUpTo.withLock { $0 = max($0, generation) }
    }

    func start(generation: Int, device: String?, bluetooth: Bool, keep: Bool, capture: Capture,
               onCaptureLost: @escaping @Sendable (Int) -> Void) async -> BackendStartOutcome {
        await withCheckedContinuation { continuation in
            queue.async {
                if self.isCancelled(generation) {
                    continuation.resume(returning: .superseded)
                    return
                }
                self.teardownLocked()
                do {
                    let engine = try Self.makeEngine(device: device, bluetooth: bluetooth, capture: capture)
                    if self.isCancelled(generation) {
                        Self.shutdown(engine)
                        continuation.resume(returning: .superseded)
                        return
                    }
                    self.engine = engine
                    self.capture = capture
                    self.activeGeneration = generation
                    self.isRecordingSession = keep
                    self.onCaptureLost = onCaptureLost
                    self.installMuteHandlerLocked(capture: capture)
                    self.watchRouteLocked(engine: engine, generation: generation)
                    continuation.resume(returning: .started)
                } catch let error as CaptureError {
                    continuation.resume(returning: .failed(error))
                } catch {
                    log.error("recorder: start failed: \(error.localizedDescription, privacy: .public)")
                    continuation.resume(returning: .failed(.engineFailed))
                }
            }
        }
    }

    func stop(generation: Int) {
        cancelUpTo(generation)
        queue.async {
            if self.activeGeneration <= generation {
                self.teardownLocked()
            }
        }
    }

    deinit {
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeRetryWork?.cancel()
        if let engine {
            try? AVAudioApplication.shared.setInputMuteStateChangeHandler(nil)
            Self.shutdown(engine)
        }
    }

    private func isCancelled(_ generation: Int) -> Bool {
        cancelledUpTo.withLock { generation <= $0 }
    }

    private func installMuteHandlerLocked(capture: Capture) {
        // Handle AirPods / Bluetooth stem mute gestures cleanly instead of letting macOS play an error chime.
        do {
            try AVAudioApplication.shared.setInputMuteStateChangeHandler { [weak capture] muted in
                capture?.setMuted(muted)
                return true
            }
        } catch {
            log.error("recorder: mute handler setup failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func watchRouteLocked(engine: AVAudioEngine, generation: Int) {
        routeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            guard let controller = self else { return }
            controller.queue.async { [weak controller] in
                controller?.scheduleRouteRecoveryLocked(for: generation)
            }
        }
    }

    private func scheduleRouteRecoveryLocked(for generation: Int) {
        guard activeGeneration == generation, engine != nil else { return }
        routeRetryWork?.cancel()
        attemptRouteRecoveryLocked(for: generation, step: 0)
    }

    private func attemptRouteRecoveryLocked(for generation: Int, step: Int) {
        guard step < Self.routeRetryDelays.count else {
            guard activeGeneration == generation else { return }
            log.error("recorder: restart after route change failed")
            let wasRecording = isRecordingSession
            let lost = onCaptureLost
            teardownLocked()
            if wasRecording { lost?(generation) }
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.activeGeneration == generation, let engine = self.engine, let capture = self.capture else {
                return
            }
            // A start() that already recovered the route is left alone. Reinstalling a running tap mid-sentence
            // drops samples collected so far.
            if engine.isRunning {
                self.routeRetryWork = nil
                return
            }
            do {
                try Self.install(capture, on: engine)
                if !engine.isRunning { try engine.start() }
                if engine.isRunning {
                    self.routeRetryWork = nil
                    return
                }
            } catch {
            }
            self.attemptRouteRecoveryLocked(for: generation, step: step + 1)
        }
        routeRetryWork = work
        queue.asyncAfter(deadline: .now() + Self.routeRetryDelays[step], execute: work)
    }

    private func teardownLocked() {
        routeRetryWork?.cancel()
        routeRetryWork = nil
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil
        if engine != nil {
            try? AVAudioApplication.shared.setInputMuteStateChangeHandler(nil)
        }
        if let engine {
            Self.shutdown(engine)
        }
        engine = nil
        capture = nil
        activeGeneration = 0
        isRecordingSession = false
        onCaptureLost = nil
    }

    /// Builds and starts an engine. Runs on `audioQueue`: reading `inputNode` for a Bluetooth headset waits on the
    /// main run loop, so this must not itself be called from the main thread.
    private static func makeEngine(device: String?, bluetooth: Bool, capture: Capture) throws -> AVAudioEngine {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        if let device, let id = Recorder.deviceID(uid: device), let unit = input.audioUnit {
            var id = id
            let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                              &id, UInt32(MemoryLayout<AudioDeviceID>.size))
            if status != noErr { log.error("recorder: pinning the input device failed (\(status, privacy: .public))") }
        }
        // A Bluetooth headset mic stays silent until the route is the call profile. Voice processing is what
        // opens that profile; without it the tap runs and every sample is zero.
        if bluetooth {
            do { try input.setVoiceProcessingEnabled(true) }
            catch { log.error("recorder: voice processing unavailable: \(error.localizedDescription, privacy: .public)") }
        }
        do {
            try install(capture, on: engine)
            engine.prepare()
            try engine.start()
            // Opening AirPods posts a configuration change from inside start() and drops the tap. Recover here,
            // on this queue, before the main thread is told the engine is ready.
            if !engine.isRunning {
                try install(capture, on: engine)
                try engine.start()
            }
            guard engine.isRunning else { throw CaptureError.engineFailed }
        } catch let error as CaptureError {
            shutdown(engine)
            throw error
        } catch {
            log.error("recorder: start failed: \(error.localizedDescription, privacy: .public)")
            shutdown(engine)
            throw CaptureError.engineFailed
        }
        return engine
    }

    private static func install(_ capture: Capture, on engine: AVAudioEngine) throws {
        let input = engine.inputNode
        let hardware = input.inputFormat(forBus: 0)
        let rendered = input.outputFormat(forBus: 0)
        // Voice processing publishes its rate on the output side. A raw headset tap must use the hardware
        // rate: the rendered format is often 44.1 kHz stereo, and forcing that onto a 24 kHz mic yields silence.
        let format: AVAudioFormat? = if input.isVoiceProcessingEnabled, rendered.sampleRate > 0, rendered.channelCount > 0 {
            rendered
        } else if hardware.sampleRate > 0, hardware.channelCount > 0 {
            hardware
        } else if rendered.sampleRate > 0, rendered.channelCount > 0 {
            rendered
        } else {
            nil
        }
        guard let format else { throw CaptureError.noInputDevice }
        capture.reset(format: format)
        input.removeTap(onBus: 0)
        // About 40 ms per buffer at 48 kHz: the meter follows syllables, not stale peaks.
        // The handler must be a method reference, not a closure: a closure formed here inherits
        // MainActor isolation, and AVAudioEngine invokes taps on its own queue, tripping the
        // runtime executor assert and crashing on the first buffer of every recording.
        input.installTap(onBus: 0, bufferSize: 2048, format: format, block: capture.tap)
        log.notice("recorder: listening at \(Int(format.sampleRate), privacy: .public) Hz, voice processing \(input.isVoiceProcessingEnabled, privacy: .public)")
    }

    private static func shutdown(_ engine: AVAudioEngine) {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        if engine.inputNode.isVoiceProcessingEnabled {
            try? engine.inputNode.setVoiceProcessingEnabled(false)
        }
    }
}

/// The audio thread's side of a recording: resampling, accumulation and the level envelope.
final class Capture: @unchecked Sendable {
    private let lock = NSLock()
    private let keep: Bool
    private let onSamples: (@Sendable ([Float]) -> Void)?
    private let onLevel: @Sendable (Float) -> Void
    private var resampler: Resampler?
    private var sourceRate: Double = 0
    private var sourceChannels: AVAudioChannelCount = 0
    private var samples: [Float] = []
    private var envelope: Float = 0
    private var muted = false

    init(keep: Bool,
         onSamples: (@Sendable ([Float]) -> Void)? = nil,
         onLevel: @escaping @Sendable (Float) -> Void) {
        self.keep = keep
        self.onSamples = onSamples
        self.onLevel = onLevel
        if keep {
            // Pre-size for 16 s of 16 kHz mono audio so typical utterances avoid repeated realloc+copy on the audio thread.
            samples.reserveCapacity(Int(AudioSamples.targetSampleRate) * 16)
        }
    }

    func reset(format: AVAudioFormat) {
        lock.withLock { adopt(format) }
    }

    func setMuted(_ muted: Bool) {
        lock.withLock { self.muted = muted }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        let (level, streamed): (Float?, [Float]?) = lock.withLock {
            if muted {
                envelope = 0
                return (0, nil)
            }
            let format = buffer.format
            if resampler == nil || format.sampleRate != sourceRate || format.channelCount != sourceChannels {
                adopt(format)
            }
            var computedLevel: Float?
            var copiedChunk: [Float]?
            let wantsStream = keep && onSamples != nil
            resampler?.convert(buffer) { chunk in
                guard !chunk.isEmpty, let base = chunk.baseAddress else { return }
                if keep { samples.append(contentsOf: chunk) }
                if wantsStream {
                    if copiedChunk == nil {
                        copiedChunk = Array(chunk)
                    } else {
                        copiedChunk?.append(contentsOf: chunk)
                    }
                }
                // Instant attack, ~180 ms release: bars rise with speech and hold between syllables.
                var rms: Float = 0
                vDSP_rmsqv(base, 1, &rms, vDSP_Length(chunk.count))
                let seconds = Float(chunk.count) / Float(AudioSamples.targetSampleRate)
                envelope += (rms - envelope) * (rms > envelope ? 1 : 1 - expf(-seconds / 0.18))
                computedLevel = min(1, (envelope * 6).squareRoot())
            }
            return (computedLevel, copiedChunk)
        }
        if let streamed, let onSamples { onSamples(streamed) }
        if let level { onLevel(level) }
    }

    private func adopt(_ format: AVAudioFormat) {
        resampler = Resampler(from: format)
        sourceRate = format.sampleRate
        sourceChannels = format.channelCount
    }

    /// The audio thread's tap entry point. Nonisolated by construction, so calling it from AVAudioEngine's queue
    /// carries no isolation check.
    func tap(_ buffer: AVAudioPCMBuffer, _ time: AVAudioTime) { append(buffer) }

    func take() -> [Float] {
        lock.withLock {
            var out: [Float] = []
            swap(&out, &samples)
            return out
        }
    }
}
