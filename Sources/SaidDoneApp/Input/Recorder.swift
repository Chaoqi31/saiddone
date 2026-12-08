import AVFoundation
import CoreAudio
import Observation
import SaidDoneCore
import SaidDoneEngines

enum CaptureError: Error, Equatable, Sendable {
    case notAuthorized
    case noInputDevice
    case engineFailed
}

/// Microphone capture at 16 kHz mono, the input device list, and the live level for the voice bar and the settings
/// meter. Stops only when told to: there is no silence auto-stop.
@MainActor @Observable
final class Recorder {
    private(set) var devices: [InputDevice] = []
    private(set) var systemDefault: String?
    /// Recent input levels, 0…1, newest last. The voice bar draws them as bars.
    private(set) var levels: [Float] = Array(repeating: 0, count: 32)
    private(set) var isRecording = false
    private(set) var isMetering = false

    /// Fires when a route change kills the input mid-recording and it cannot be restarted (the microphone
    /// disappeared). The recording then ends with whatever was captured, instead of silently keeping a dead
    /// tap until the user stops it.
    var onCaptureLost: (() -> Void)?

    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var capture: Capture?
    @ObservationIgnored private var routeObserver: NSObjectProtocol?
    /// Headset mics renegotiate when recording starts. The input format is 0 Hz until that finishes, so a single
    /// failed restart must not end the take.
    @ObservationIgnored private var routeRetry: Task<Void, Never>?
    /// Bumped every time the engine is torn down. An open that finishes after that sees a newer token and drops
    /// the engine it just built, instead of resurrecting a recording the user already stopped.
    @ObservationIgnored private var token = 0
    /// Every engine mutation goes here. `inputNode` on AirPods waits for a main-thread audio callback; calling it
    /// on the main thread deadlocks the whole app, including launch.
    @ObservationIgnored private let audioQueue = DispatchQueue(label: "com.saiddone.recorder.audio", qos: .userInitiated)

    init() {
        refreshDevices()
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let refresh: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in self?.refreshDevices() }
        }
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, refresh)
        address.mSelector = kAudioHardwarePropertyDefaultInputDevice
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, refresh)
    }

    /// Starts recording from the chosen microphone. Returns whether the choice had to be substituted because the
    /// chosen device is not connected. The engine comes up off the main thread, so a Bluetooth headset cannot
    /// freeze the app while Core Audio renegotiates.
    @discardableResult
    func start(_ choice: MicrophoneChoice) async throws(CaptureError) -> Bool {
        stopEngine()
        let substituted = try await listen(choice, keep: true)
        guard engine != nil else { return substituted }
        isRecording = true
        return substituted
    }

    func stop() -> AudioSamples {
        let samples = capture?.take() ?? []
        stopEngine()
        return AudioSamples(samples: samples)
    }

    func discard() { stopEngine() }

    /// The settings meter: levels without keeping audio. A recording takes over the microphone.
    func startMeter(_ choice: MicrophoneChoice) {
        guard !isRecording else { return }
        Task { await runMeter(choice) }
    }

    private func runMeter(_ choice: MicrophoneChoice) async {
        guard !isRecording else { return }
        stopEngine()
        guard !isRecording else { return }
        do {
            _ = try await listen(choice, keep: false)
            guard engine != nil, !isRecording else { return }
            isMetering = true
        } catch {
            log.error("recorder: meter failed: \(String(describing: error), privacy: .public)")
        }
    }

    func stopMeter() {
        guard isMetering else { return }
        stopEngine()
    }

    // MARK: - Engine

    /// Opens the microphone without blocking the main thread. Returns once the engine is running, or once a newer
    /// `stopEngine` has made this attempt obsolete.
    private func listen(_ choice: MicrophoneChoice, keep: Bool) async throws(CaptureError) -> Bool {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { throw .notAuthorized }
        refreshDevices()
        let resolution = choice.resolve(devices, systemDefault: systemDefault)
        let token = self.token
        let capture = Capture(keep: keep) { [weak self] level in
            Task { @MainActor in self?.push(level) }
        }
        self.capture = capture
        let device = resolution.uid
        let bluetooth = devices.first(where: { $0.id == device })?.transport == .bluetooth
        let box = EngineBox()
        let queue = audioQueue
        let result: Result<Void, CaptureError> = await withCheckedContinuation { continuation in
            queue.async {
                do {
                    box.store(try Self.makeEngine(device: device, bluetooth: bluetooth, capture: capture))
                    continuation.resume(returning: .success(()))
                } catch let error as CaptureError {
                    continuation.resume(returning: .failure(error))
                } catch {
                    log.error("recorder: start failed: \(error.localizedDescription, privacy: .public)")
                    continuation.resume(returning: .failure(.engineFailed))
                }
            }
        }
        // The user stopped, or another open replaced this one, while Core Audio was still negotiating.
        guard token == self.token else {
            if let engine = box.take() { queue.async { Self.shutdown(engine) } }
            return resolution.substituted
        }
        switch result {
        case let .failure(error):
            self.capture = nil
            throw error
        case .success:
            guard let engine = box.take() else {
                self.capture = nil
                throw CaptureError.engineFailed
            }
            self.engine = engine
            watchRoute(of: engine)
            return resolution.substituted
        }
    }

    private func watchRoute(of engine: AVAudioEngine) {
        routeObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.restartAfterRouteChange() }
        }
    }

    /// Builds and starts an engine. Runs on `audioQueue`: reading `inputNode` for a Bluetooth headset waits on the
    /// main run loop, so this must not itself be called from the main thread.
    nonisolated private static func makeEngine(device: String?, bluetooth: Bool, capture: Capture) throws -> AVAudioEngine {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        if let device, let id = deviceID(uid: device), let unit = input.audioUnit {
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

    nonisolated private static func install(_ capture: Capture, on engine: AVAudioEngine) throws {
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

    nonisolated private static func shutdown(_ engine: AVAudioEngine) {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        if engine.inputNode.isVoiceProcessingEnabled {
            try? engine.inputNode.setVoiceProcessingEnabled(false)
        }
    }

    private func restartAfterRouteChange() {
        routeRetry?.cancel()
        routeRetry = Task { @MainActor [weak self] in
            // Opening AirPods switches them into the call profile. For a few hundred milliseconds the input
            // reports 0 Hz; treating that as "the microphone disappeared" ends the recording before anyone speaks.
            let waits: [Duration] = [.milliseconds(40), .milliseconds(120), .milliseconds(250), .milliseconds(500)]
            for wait in waits {
                try? await Task.sleep(for: wait)
                guard let self, !Task.isCancelled else { return }
                // A start() that already recovered the route is left alone. Reinstalling a running tap
                // mid-sentence drops the samples collected so far.
                if self.engine?.isRunning == true { return }
                if await self.reinstallRunningTap() { return }
            }
            guard let self, !Task.isCancelled else { return }
            log.error("recorder: restart after route change failed")
            let wasRecording = self.isRecording
            self.stopEngine()
            if wasRecording { self.onCaptureLost?() }
        }
    }

    /// Reinstalls the tap on the live input format and starts the engine if the route change stopped it.
    private func reinstallRunningTap() async -> Bool {
        guard !Task.isCancelled, let engine, let capture else { return false }
        let token = self.token
        let queue = audioQueue
        let installed: Bool = await withCheckedContinuation { continuation in
            queue.async {
                do {
                    try Self.install(capture, on: engine)
                    if !engine.isRunning { try engine.start() }
                    continuation.resume(returning: true)
                } catch {
                    continuation.resume(returning: false)
                }
            }
        }
        guard token == self.token, self.engine === engine else { return false }
        return installed
    }

    private func stopEngine() {
        token &+= 1
        routeRetry?.cancel()
        routeRetry = nil
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil
        let engine = engine
        self.engine = nil
        capture = nil
        isRecording = false
        isMetering = false
        levels = Array(repeating: 0, count: levels.count)
        if let engine { audioQueue.async { Self.shutdown(engine) } }
    }

    private func push(_ level: Float) {
        guard engine != nil else { return }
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

    nonisolated private static func deviceID(uid: String) -> AudioDeviceID? {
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

    nonisolated private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    nonisolated private static func uint32(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32 {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value)
        return value
    }
}

/// Carries an engine from the audio queue back to the main actor. `AVAudioEngine` is not `Sendable`.
private final class EngineBox: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: AVAudioEngine?

    func store(_ engine: AVAudioEngine) { lock.withLock { self.engine = engine } }

    func take() -> AVAudioEngine? { lock.withLock { defer { engine = nil }; return engine } }
}

/// The audio thread's side of a recording: resampling, accumulation and the level envelope.
private final class Capture: @unchecked Sendable {
    private let lock = NSLock()
    private let keep: Bool
    private let onLevel: @Sendable (Float) -> Void
    private var resampler: Resampler?
    private var sourceRate: Double = 0
    private var sourceChannels: AVAudioChannelCount = 0
    private var samples: [Float] = []
    private var envelope: Float = 0

    init(keep: Bool, onLevel: @escaping @Sendable (Float) -> Void) {
        self.keep = keep
        self.onLevel = onLevel
    }

    func reset(format: AVAudioFormat) {
        lock.withLock { adopt(format) }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        let level: Float? = lock.withLock {
            let format = buffer.format
            if resampler == nil || format.sampleRate != sourceRate || format.channelCount != sourceChannels {
                adopt(format)
            }
            guard let chunk = resampler?.convert(buffer), !chunk.isEmpty else { return nil }
            if keep { samples.append(contentsOf: chunk) }
            // Instant attack, ~180 ms release: bars rise with speech and hold between syllables.
            let rms = (chunk.reduce(0) { $0 + $1 * $1 } / Float(chunk.count)).squareRoot()
            let seconds = Float(chunk.count) / Float(AudioSamples.targetSampleRate)
            envelope += (rms - envelope) * (rms > envelope ? 1 : 1 - expf(-seconds / 0.18))
            return min(1, (envelope * 6).squareRoot())
        }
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

    func take() -> [Float] { lock.withLock { samples } }
}
