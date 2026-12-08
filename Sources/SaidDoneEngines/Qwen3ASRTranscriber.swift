import Darwin
import Foundation
import Hub
import os
import SaidDoneCore

private let log = Logger(subsystem: "com.saiddone.engines", category: "qwen-asr")

/// On-device Qwen3-ASR through mlx-audio. The weights already on disk are that project's MLX build, so a warm
/// Python process loads them once and transcribes each utterance. The chat model stays on its own MLX.
actor Qwen3ASRTranscriber: Transcriber, LocalEngine {
    typealias WorkerStarter = @Sendable (URL, URL, Proxy?) async throws -> Worker

    private let model: QwenASRModel
    private let files: ModelFiles
    private var proxy: Proxy?
    private var worker: Worker?
    private var loading: Task<Worker, any Error>?
    private var generation: UInt64 = 0
    private let startWorker: WorkerStarter

    init(model: QwenASRModel, files: ModelFiles, proxy: Proxy? = nil,
         startWorker: @escaping WorkerStarter = Qwen3ASRTranscriber.defaultStartWorker) {
        self.model = model
        self.files = files
        self.proxy = proxy
        self.startWorker = startWorker
    }

    func updateProxy(_ proxy: Proxy?) {
        self.proxy = proxy
    }

    func load() async throws(EngineError) { _ = try await activeWorker() }

    /// Stops any active or in-flight worker cleanly (close stdin, SIGTERM, brief grace wait, SIGKILL).
    func shutdown() async {
        generation &+= 1
        let pending = loading
        loading = nil
        pending?.cancel()
        let active = worker
        worker = nil
        if let active {
            await active.shutdown()
        }
    }

    func transcribe(_ audio: AudioSamples, hints: RecognitionHints) async throws(EngineError) -> String {
        if let current = worker, !current.isRunning {
            worker = nil
            await current.shutdown()
        }
        let url = FileManager.default.temporaryDirectory.appending(path: "SaidDone-qwen-\(UUID().uuidString).wav")
        var running: Worker?
        do {
            try audio.wavData().write(to: url, options: .atomic)
            defer { try? FileManager.default.removeItem(at: url) }
            let active = try await activeWorker()
            running = active
            return try await active.transcribe(wav: url, hints: hints)
        } catch let error as EngineError {
            if let active = running, shouldResetWorker(after: error, worker: active) {
                if worker === active { worker = nil }
                await active.shutdown()
            }
            throw error
        } catch is CancellationError {
            throw .cancelled
        } catch {
            if let active = running, !active.isRunning {
                if worker === active { worker = nil }
                await active.shutdown()
            }
            throw Task.isCancelled ? .cancelled : .badResponse
        }
    }

    private func shouldResetWorker(after error: EngineError, worker: Worker) -> Bool {
        if !worker.isRunning { return true }
        switch error {
        case .badResponse, .timedOut: return true
        default: return false
        }
    }

    private func activeWorker() async throws(EngineError) -> Worker {
        if let worker, worker.isRunning { return worker }
        if let dead = worker {
            worker = nil
            await dead.shutdown()
        }
        guard let weights = files.qwenASRDirectory(model) else { throw .modelMissing }
        let gen = generation
        let task: Task<Worker, any Error>
        if let existing = loading {
            task = existing
        } else {
            let modelsRoot = files.root
            let proxy = proxy
            let startWorker = startWorker
            task = Task {
                try await startWorker(modelsRoot, weights, proxy)
            }
            loading = task
        }
        do {
            let started = try await task.value
            guard generation == gen else {
                await started.shutdown()
                throw EngineError.cancelled
            }
            if loading == task { loading = nil }
            guard started.isRunning else {
                let cause = started.diagnosticCause(fallback: "Qwen3-ASR worker exited unexpectedly")
                await started.shutdown()
                throw EngineError.rejected(cause)
            }
            worker = started
            return started
        } catch let error as EngineError {
            if loading == task { loading = nil }
            throw error
        } catch is CancellationError {
            if loading == task { loading = nil }
            throw .cancelled
        } catch {
            if loading == task { loading = nil }
            throw Task.isCancelled ? .cancelled : .rejected(Self.conciseCause(error.localizedDescription))
        }
    }

    private static func defaultStartWorker(modelsRoot: URL, weights: URL, proxy: Proxy?) async throws -> Worker {
        let python = try await QwenASRRuntime.python(beside: modelsRoot, proxy: proxy)
        try Task.checkCancellation()
        let started: Worker
        do {
            started = try Worker(python: python, weights: weights)
        } catch {
            throw EngineError.rejected("Failed to start Qwen3-ASR worker: \(conciseCause(error.localizedDescription))")
        }
        do {
            try await started.ready()
            return started
        } catch {
            await started.shutdown()
            throw error
        }
    }

    static func download(_ model: QwenASRModel, into files: ModelFiles, endpoint: String,
                         progress: @escaping @Sendable (Double) -> Void) async throws {
        _ = try await HubApi(downloadBase: files.root, endpoint: endpoint)
            .snapshot(from: Hub.Repo(id: model.rawValue), matching: ["*.safetensors", "*.json", "*.txt"]) {
                progress($0.fractionCompleted)
            }
    }

    fileprivate static func conciseCause(_ raw: String, maxLength: Int = 220) -> String {
        let lines = raw
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let tail = lines.suffix(2).joined(separator: " | ")
        let summary = tail.isEmpty ? raw.trimmingCharacters(in: .whitespacesAndNewlines) : tail
        guard summary.count > maxLength else { return summary }
        return String(summary.prefix(maxLength - 1)) + "…"
    }
}

// MARK: - Runtime

/// The mlx-audio install SaidDone keeps next to its model folder. Reused once `import mlx_audio.stt` works.
enum QwenASRRuntime {
    struct CommandResult: Sendable {
        let status: Int32
        let output: String
        let timedOut: Bool
        let cancelled: Bool
    }

    static func python(beside modelsRoot: URL, proxy: Proxy? = nil) async throws(EngineError) -> URL {
        let root = modelsRoot.deletingLastPathComponent().appending(path: "QwenASR", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        } catch {
            throw .rejected("Cannot create Qwen3-ASR runtime directory: \(error.localizedDescription)")
        }
        let python = root.appending(path: "venv/bin/python3")
        if FileManager.default.isExecutableFile(atPath: python.path) {
            let probe = await Self.run(python, ["-c", "import mlx_audio.stt"], timeout: .seconds(15))
            if probe.cancelled { throw .cancelled }
            if !probe.timedOut, probe.status == 0 {
                return python
            }
        }
        guard let uv = uvExecutable() else {
            throw .rejected("uv is required to set up Qwen3-ASR (install uv and make sure it is on PATH)")
        }
        let env = environment(proxy: proxy)
        let venv = root.appending(path: "venv")
        let created = await run(uv, ["venv", "--python", "3.12", venv.path], environment: env, timeout: .seconds(120))
        if created.cancelled { throw .cancelled }
        if created.timedOut { throw .rejected("Timed out creating Qwen3-ASR Python environment") }
        guard created.status == 0 else {
            log.error("uv venv failed: \(created.output, privacy: .public)")
            let cause = Qwen3ASRTranscriber.conciseCause(created.output)
            throw .rejected(cause.isEmpty ? "uv venv failed (exit \(created.status))" : "uv venv failed: \(cause)")
        }
        // Pinned to the release this worker calls. A newer mlx-audio can rename generate's arguments.
        let installed = await run(uv, ["pip", "install", "--python", python.path, "mlx-audio==0.6.8"],
                                  environment: env, timeout: .seconds(300))
        if installed.cancelled { throw .cancelled }
        if installed.timedOut { throw .rejected("Timed out installing mlx-audio for Qwen3-ASR") }
        guard installed.status == 0 else {
            log.error("mlx-audio install failed: \(installed.output, privacy: .public)")
            let cause = Qwen3ASRTranscriber.conciseCause(installed.output)
            throw .rejected(cause.isEmpty ? "mlx-audio install failed (exit \(installed.status))"
                                          : "mlx-audio install failed: \(cause)")
        }
        return python
    }

    static func uvExecutable(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        var candidates: [URL] = []
        if let path = environment["PATH"] {
            for entry in path.split(separator: ":") where !entry.isEmpty {
                let expanded = NSString(string: String(entry)).expandingTildeInPath
                candidates.append(URL(fileURLWithPath: expanded, isDirectory: true).appending(path: "uv"))
            }
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        candidates.append(contentsOf: [
            home.appending(path: ".local/bin/uv"),
            URL(fileURLWithPath: "/opt/homebrew/bin/uv"),
            URL(fileURLWithPath: "/usr/local/bin/uv"),
            home.appending(path: ".cargo/bin/uv"),
        ])
        var seen = Set<String>()
        for url in candidates {
            let standardized = url.standardizedFileURL.path
            guard seen.insert(standardized).inserted else { continue }
            if FileManager.default.isExecutableFile(atPath: standardized) {
                return url
            }
        }
        return nil
    }

    static func environment(base: [String: String] = ProcessInfo.processInfo.environment,
                            proxy: Proxy? = nil) -> [String: String] {
        var env = base
        if let proxy {
            let value = "http://\(proxy.host):\(proxy.port)"
            for key in ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"] {
                env[key] = value
            }
            return env
        }
        for (upper, lower) in [("HTTP_PROXY", "http_proxy"), ("HTTPS_PROXY", "https_proxy"), ("ALL_PROXY", "all_proxy")] {
            if let value = env[upper], !value.isEmpty, env[lower]?.isEmpty ?? true {
                env[lower] = value
            } else if let value = env[lower], !value.isEmpty, env[upper]?.isEmpty ?? true {
                env[upper] = value
            }
        }
        return env
    }

    /// Reads both pipes while the process runs, so a chatty installer cannot fill a pipe and stall.
    /// Honors task cancellation and enforces a timeout so a hung installer cannot block forever.
    static func run(_ executable: URL, _ arguments: [String], environment: [String: String]? = nil,
                    timeout: Duration = .seconds(300)) async -> CommandResult {
        if Task.isCancelled {
            return CommandResult(status: -1, output: "", timedOut: false, cancelled: true)
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let environment { process.environment = environment }

        struct State {
            var continuation: CheckedContinuation<CommandResult, Never>?
            var output = Data()
            var started = false
            var terminated = false
            var timedOut = false
            var cancelled = false
        }
        let maxOutputBytes = 64 * 1024
        let state = OSAllocatedUnfairLock(initialState: State())
        let timeoutTimer = CancellableTimer {
            let shouldKill = state.withLock { s -> Bool in
                guard s.started, !s.terminated else { return false }
                s.timedOut = true
                return true
            }
            if shouldKill {
                Self.terminate(process)
            }
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let alreadyCancelled = state.withLock { s -> Bool in
                    if s.cancelled || Task.isCancelled {
                        s.cancelled = true
                        return true
                    }
                    s.continuation = continuation
                    return false
                }
                if alreadyCancelled {
                    timeoutTimer.cancel()
                    continuation.resume(returning: CommandResult(status: -1, output: "", timedOut: false, cancelled: true))
                    return
                }

                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = pipe
                pipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    guard !chunk.isEmpty else {
                        handle.readabilityHandler = nil
                        return
                    }
                    state.withLock { s in
                        s.output.append(chunk)
                        if s.output.count > maxOutputBytes {
                            s.output.removeFirst(s.output.count - maxOutputBytes)
                        }
                    }
                }
                process.terminationHandler = { proc in
                    timeoutTimer.cancel()
                    pipe.fileHandleForReading.readabilityHandler = nil
                    let rest = pipe.fileHandleForReading.readDataToEndOfFile()
                    let snapshot = state.withLock { s -> (CheckedContinuation<CommandResult, Never>?, Data, Bool, Bool) in
                        s.terminated = true
                        if !rest.isEmpty {
                            s.output.append(rest)
                            if s.output.count > maxOutputBytes {
                                s.output.removeFirst(s.output.count - maxOutputBytes)
                            }
                        }
                        let cont = s.continuation
                        s.continuation = nil
                        return (cont, s.output, s.timedOut, s.cancelled)
                    }
                    snapshot.0?.resume(returning: CommandResult(
                        status: proc.terminationStatus,
                        output: String(decoding: snapshot.1, as: UTF8.self),
                        timedOut: snapshot.2,
                        cancelled: snapshot.3))
                }

                do {
                    try process.run()
                    let cancelNow = state.withLock { s -> Bool in
                        s.started = true
                        return s.cancelled
                    }
                    if cancelNow {
                        timeoutTimer.cancel()
                        Self.terminate(process)
                    } else {
                        timeoutTimer.schedule(after: max(0.01, timeout.seconds))
                    }
                } catch {
                    timeoutTimer.cancel()
                    pipe.fileHandleForReading.readabilityHandler = nil
                    let cont = state.withLock { s -> CheckedContinuation<CommandResult, Never>? in
                        s.terminated = true
                        let cont = s.continuation
                        s.continuation = nil
                        return cont
                    }
                    cont?.resume(returning: CommandResult(status: 1, output: error.localizedDescription,
                                                          timedOut: false, cancelled: false))
                }
            }
        } onCancel: {
            timeoutTimer.cancel()
            let shouldKill = state.withLock { s -> Bool in
                s.cancelled = true
                return s.started && !s.terminated
            }
            if shouldKill {
                Self.terminate(process)
            }
        }
    }

    private static func terminate(_ process: Process) {
        if process.isRunning {
            process.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(300)) {
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
        }
    }
}

// MARK: - Worker

/// One mlx-audio process. Stdout is a line of JSON per result; library logs stay on stderr.
final class Worker: @unchecked Sendable {
    private static let maxStderrBytes = 4096

    private let process: Process
    private let stdin: FileHandle
    private let stdoutHandle: FileHandle
    private let stderrHandle: FileHandle
    private let lines: LinePump
    private let writeLock = NSLock()
    private var nextID = 0
    private var stdinClosed = false
    private let stderrTail = OSAllocatedUnfairLock(initialState: Data())

    var isRunning: Bool { process.isRunning }

    convenience init(python: URL, weights: URL) throws {
        let root = python.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = root.appending(path: "worker.py")
        try Data(Self.source.utf8).write(to: script, options: .atomic)
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONUNBUFFERED"] = "1"
        environment["PYTHONWARNINGS"] = "ignore"
        environment["HF_HUB_OFFLINE"] = "1"
        try self.init(executable: python, arguments: [script.path, weights.path], environment: environment)
    }

    init(executable: URL, arguments: [String], environment: [String: String]? = nil) throws {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let environment { process.environment = environment }
        let input = Pipe()
        let output = Pipe()
        let errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors

        self.process = process
        self.stdin = input.fileHandleForWriting
        self.stdoutHandle = output.fileHandleForReading
        self.stderrHandle = errors.fileHandleForReading
        let lines = LinePump()
        self.lines = lines

        let stderrTail = self.stderrTail
        errors.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            stderrTail.withLock { tail in
                tail.append(chunk)
                if tail.count > Self.maxStderrBytes {
                    tail.removeFirst(tail.count - Self.maxStderrBytes)
                }
            }
        }
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                lines.finish()
                handle.readabilityHandler = nil
                return
            }
            lines.append(data)
        }
        try process.run()
    }

    deinit {
        stdoutHandle.readabilityHandler = nil
        stderrHandle.readabilityHandler = nil
        closeStdin()
        lines.finish(with: EngineError.cancelled)
        if process.isRunning {
            let proc = process
            proc.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(400)) {
                if proc.isRunning {
                    kill(proc.processIdentifier, SIGKILL)
                }
            }
        }
    }

    func shutdown(gracePeriod: Duration = .milliseconds(400)) async {
        closeStdin()
        lines.finish(with: EngineError.cancelled)
        guard process.isRunning else {
            stdoutHandle.readabilityHandler = nil
            stderrHandle.readabilityHandler = nil
            return
        }
        process.terminate()
        let exited = await waitForTermination(timeout: gracePeriod)
        if !exited, process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            _ = await waitForTermination(timeout: .milliseconds(300))
        }
        stdoutHandle.readabilityHandler = nil
        stderrHandle.readabilityHandler = nil
    }

    func ready(timeout seconds: Double = 180) async throws {
        let line: String
        do {
            line = try await lines.nextLine(waiting: seconds)
        } catch EngineError.badResponse {
            throw EngineError.rejected(diagnosticCause(fallback: "Qwen3-ASR worker exited before becoming ready"))
        } catch EngineError.timedOut {
            throw EngineError.timedOut
        }
        guard let message = try? JSONDecoder().decode(Message.self, from: Data(line.utf8)),
              message.ready == true
        else {
            throw EngineError.rejected(diagnosticCause(fallback: "Qwen3-ASR worker returned an invalid startup response"))
        }
    }

    func transcribe(wav: URL, hints: RecognitionHints, timeout seconds: Double = 120) async throws -> String {
        let id: Int = try writeLock.withLock {
            guard !stdinClosed else { throw EngineError.badResponse }
            nextID += 1
            let assigned = nextID
            let request = Request(id: assigned, wav: wav.path, language: hints.language?.rawValue,
                                  hotwords: hints.vocabulary.filter { !$0.isEmpty })
            var body = try JSONEncoder().encode(request)
            body.append(0x0A)
            try stdin.write(contentsOf: body)
            return assigned
        }
        let line: String
        do {
            line = try await lines.response(for: id, waiting: seconds)
        } catch EngineError.badResponse {
            if let summary = stderrSummary() {
                throw EngineError.rejected("Qwen3-ASR worker crashed: \(summary)")
            }
            throw EngineError.badResponse
        }
        guard let message = try? JSONDecoder().decode(Message.self, from: Data(line.utf8)) else {
            throw EngineError.badResponse
        }
        if let error = message.error, !error.isEmpty {
            throw EngineError.rejected("Qwen3-ASR failed: \(Qwen3ASRTranscriber.conciseCause(error))")
        }
        return message.text ?? ""
    }

    func stderrSummary() -> String? {
        let raw = stderrTail.withLock { String(decoding: $0, as: UTF8.self) }
        let concise = Qwen3ASRTranscriber.conciseCause(raw)
        return concise.isEmpty ? nil : concise
    }

    func diagnosticCause(fallback: String) -> String {
        if let detail = stderrSummary() {
            return "\(fallback): \(detail)"
        }
        return fallback
    }

    private func closeStdin() {
        writeLock.withLock {
            guard !stdinClosed else { return }
            stdinClosed = true
            try? stdin.close()
        }
    }

    private func waitForTermination(timeout: Duration) async -> Bool {
        if !process.isRunning { return true }
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while process.isRunning, clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(15))
        }
        return !process.isRunning
    }

    private struct Request: Encodable {
        var id: Int
        var wav: String
        var language: String?
        var hotwords: [String]
    }

    private struct Message: Decodable {
        var ready: Bool?
        var id: Int?
        var text: String?
        var error: String?
    }

    /// Talks JSON lines so a transcription never has to be scraped out of a log.
    static let source = #"""
    import json
    import os
    import signal
    import sys
    import threading
    import time
    import wave


    def read_wav(path):
        import numpy as np

        with wave.open(path, "rb") as handle:
            if handle.getnchannels() != 1 or handle.getsampwidth() != 2:
                raise ValueError("expected 16-bit mono wav")
            rate = handle.getframerate() or 16000
            frames = handle.readframes(handle.getnframes())
        audio = np.frombuffer(frames, dtype="<i2").astype(np.float32) / 32768.0
        return audio, rate


    def generate_kwargs(audio, rate, request):
        # 768 is far above real speech and stops a decode that never emits end-of-sequence.
        kwargs = {"verbose": False, "temperature": 0.0, "max_tokens": 768}
        language = request.get("language")
        if language:
            kwargs["language"] = language
        hotwords = [word for word in (request.get("hotwords") or []) if word]
        if hotwords:
            kwargs["hotwords"] = hotwords
        # Decode reads the whole model once per token. Batching 20s chunks shares that read.
        # Measured on an 83s take: 8.2s in one pass, 4.5s chunked, with the same words.
        if len(audio) / float(rate) > 20:
            kwargs["chunk_duration"] = 20.0
            kwargs["batch_size"] = 4
        return kwargs


    def clean(text):
        marker = "<asr_text>"
        if marker in text:
            text = text.split(marker, 1)[1]
        return text.strip()


    def _flush_quietly(out):
        for stream in (out, sys.stderr):
            try:
                stream.flush()
            except Exception:
                pass


    def _watch_parent(parent_pid, real_out):
        while True:
            time.sleep(0.5)
            if os.getppid() != parent_pid:
                _flush_quietly(real_out)
                os._exit(0)


    def main():
        real_out = sys.stdout

        def _handle_signal(_signum, _frame):
            _flush_quietly(real_out)
            raise SystemExit(0)

        signal.signal(signal.SIGTERM, _handle_signal)
        signal.signal(signal.SIGINT, _handle_signal)
        threading.Thread(target=_watch_parent, args=(os.getppid(), real_out), daemon=True).start()

        sys.stdout = sys.stderr
        from mlx_audio.stt.utils import load_model

        model = load_model(sys.argv[1])
        sys.stdout = real_out
        try:
            real_out.write(json.dumps({"ready": True}) + "\n")
            real_out.flush()
        except BrokenPipeError:
            return

        try:
            while True:
                line = sys.stdin.readline()
                if not line:
                    break
                line = line.strip()
                if not line:
                    continue
                request = json.loads(line)
                try:
                    audio, rate = read_wav(request["wav"])
                    kwargs = generate_kwargs(audio, rate, request)
                    sys.stdout = sys.stderr
                    try:
                        try:
                            result = model.generate(audio, **kwargs)
                        except Exception:
                            if "batch_size" not in kwargs:
                                raise
                            # A batch that does not fit falls back to one pass. The words stay the same.
                            kwargs.pop("batch_size", None)
                            kwargs.pop("chunk_duration", None)
                            result = model.generate(audio, **kwargs)
                    finally:
                        sys.stdout = real_out
                    if isinstance(result, list):
                        result = result[0]
                    payload = {"id": request.get("id"), "text": clean(getattr(result, "text", "") or "")}
                except Exception as error:
                    sys.stdout = real_out
                    payload = {"id": request.get("id"), "error": str(error)}
                try:
                    real_out.write(json.dumps(payload, ensure_ascii=False) + "\n")
                    real_out.flush()
                except BrokenPipeError:
                    break
        finally:
            _flush_quietly(real_out)


    if __name__ == "__main__":
        main()
    """#
}

/// Sendable one-shot timer backed by a cancellable `DispatchSourceTimer`.
private final class CancellableTimer: @unchecked Sendable {
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var cancelled = false
    private let action: @Sendable () -> Void

    init(action: @escaping @Sendable () -> Void) {
        self.action = action
    }

    func schedule(after seconds: Double) {
        lock.lock()
        guard !cancelled else {
            lock.unlock()
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + seconds)
        timer.setEventHandler { [weak self] in
            self?.fire()
        }
        self.timer = timer
        lock.unlock()
        timer.resume()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let active = timer
        timer = nil
        lock.unlock()
        active?.cancel()
    }

    private func fire() {
        lock.lock()
        let shouldFire = !cancelled
        cancelled = true
        let active = timer
        timer = nil
        lock.unlock()
        active?.cancel()
        if shouldFire { action() }
    }
}

/// Thread-safe JSON-line router for the worker's stdout:
/// - Lines carrying a monotonic integer `"id"` route directly to the waiter registered for that `id`.
/// - Un-keyed lines (such as `{"ready": true}`) route FIFO to `nextLine(waiting:)`.
/// - Honors task cancellation immediately via `withTaskCancellationHandler` and cancels timeout timers on fulfillment.
final class LinePump: @unchecked Sendable {
    private struct Envelope: Decodable {
        let id: Int?
    }

    private struct Waiter {
        let token: UInt64
        let continuation: CheckedContinuation<String, Error>
        let timeout: CancellableTimer
    }

    private let lock = NSLock()
    private var buffer = Data()
    private var queuedLines: [String] = []
    private var bufferedByID: [Int: String] = [:]
    private var bufferedIDOrder: [Int] = []
    private var closedIDs: Set<Int> = []
    private var lineWaiters: [Waiter] = []
    private var idWaiters: [Int: Waiter] = [:]
    private var nextToken: UInt64 = 0
    private var pendingTokens: Set<UInt64> = []
    private var cancelledTokens: Set<UInt64> = []
    private var finished = false
    private var finishError: EngineError = .badResponse

    func append(_ data: Data) {
        var deliveries: [(CheckedContinuation<String, Error>, String)] = []
        lock.lock()
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[..<newline]
            buffer.removeSubrange(...newline)
            let text = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }

            if let id = extractID(from: text) {
                if let waiter = idWaiters.removeValue(forKey: id) {
                    waiter.timeout.cancel()
                    deliveries.append((waiter.continuation, text))
                } else if !closedIDs.contains(id) {
                    if bufferedByID[id] == nil {
                        bufferedIDOrder.append(id)
                    }
                    bufferedByID[id] = text
                    while bufferedIDOrder.count > 64 {
                        let oldest = bufferedIDOrder.removeFirst()
                        bufferedByID.removeValue(forKey: oldest)
                    }
                }
            } else if !lineWaiters.isEmpty {
                let waiter = lineWaiters.removeFirst()
                waiter.timeout.cancel()
                deliveries.append((waiter.continuation, text))
            } else {
                queuedLines.append(text)
            }
        }
        lock.unlock()
        for (continuation, text) in deliveries {
            continuation.resume(returning: text)
        }
    }

    func finish(with error: EngineError = .badResponse) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        finishError = error
        let pendingLines = lineWaiters
        let pendingIDs = Array(idWaiters.values)
        lineWaiters.removeAll()
        idWaiters.removeAll()
        lock.unlock()
        for waiter in pendingLines {
            waiter.timeout.cancel()
            waiter.continuation.resume(throwing: error)
        }
        for waiter in pendingIDs {
            waiter.timeout.cancel()
            waiter.continuation.resume(throwing: error)
        }
    }

    func nextLine(waiting seconds: Double) async throws -> String {
        try await wait(key: nil, seconds: seconds)
    }

    func response(for requestID: Int, waiting seconds: Double) async throws -> String {
        try await wait(key: requestID, seconds: seconds)
    }

    private func wait(key: Int?, seconds: Double) async throws -> String {
        let token: UInt64 = lock.withLock {
            nextToken &+= 1
            pendingTokens.insert(nextToken)
            return nextToken
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                pendingTokens.remove(token)
                if cancelledTokens.remove(token) != nil || Task.isCancelled {
                    if let key { recordClosedID(key) }
                    lock.unlock()
                    continuation.resume(throwing: EngineError.cancelled)
                    return
                }
                if let key {
                    if let buffered = bufferedByID.removeValue(forKey: key) {
                        bufferedIDOrder.removeAll { $0 == key }
                        lock.unlock()
                        continuation.resume(returning: buffered)
                        return
                    }
                } else if !queuedLines.isEmpty {
                    let line = queuedLines.removeFirst()
                    lock.unlock()
                    continuation.resume(returning: line)
                    return
                }
                if finished {
                    let error = finishError
                    lock.unlock()
                    continuation.resume(throwing: error)
                    return
                }
                let timeout = CancellableTimer { [weak self] in
                    self?.expire(token: token, key: key)
                }
                let waiter = Waiter(token: token, continuation: continuation, timeout: timeout)
                if let key {
                    if let displaced = idWaiters.updateValue(waiter, forKey: key) {
                        displaced.timeout.cancel()
                        lock.unlock()
                        displaced.continuation.resume(throwing: EngineError.cancelled)
                        timeout.schedule(after: seconds)
                        return
                    }
                } else {
                    lineWaiters.append(waiter)
                }
                lock.unlock()
                timeout.schedule(after: seconds)
            }
        } onCancel: {
            self.cancel(token: token, key: key)
        }
    }

    private func expire(token: UInt64, key: Int?) {
        let waiter = removeWaiter(token: token, key: key, recordClosed: true)
        waiter?.continuation.resume(throwing: EngineError.timedOut)
    }

    private func cancel(token: UInt64, key: Int?) {
        lock.lock()
        if pendingTokens.remove(token) != nil {
            cancelledTokens.insert(token)
            if let key { recordClosedID(key) }
            lock.unlock()
            return
        }
        let waiter = removeWaiterLocked(token: token, key: key, recordClosed: true)
        lock.unlock()
        waiter?.timeout.cancel()
        waiter?.continuation.resume(throwing: EngineError.cancelled)
    }

    private func removeWaiter(token: UInt64, key: Int?, recordClosed: Bool) -> Waiter? {
        lock.lock()
        let waiter = removeWaiterLocked(token: token, key: key, recordClosed: recordClosed)
        lock.unlock()
        waiter?.timeout.cancel()
        return waiter
    }

    private func removeWaiterLocked(token: UInt64, key: Int?, recordClosed: Bool) -> Waiter? {
        if let key {
            guard let existing = idWaiters[key], existing.token == token else { return nil }
            idWaiters.removeValue(forKey: key)
            if recordClosed { recordClosedID(key) }
            return existing
        }
        guard let index = lineWaiters.firstIndex(where: { $0.token == token }) else { return nil }
        return lineWaiters.remove(at: index)
    }

    private func recordClosedID(_ id: Int) {
        closedIDs.insert(id)
        if closedIDs.count > 256, let maxID = closedIDs.max() {
            closedIDs = closedIDs.filter { $0 > maxID - 128 }
        }
    }

    private func extractID(from text: String) -> Int? {
        guard text.first == "{",
              let envelope = try? JSONDecoder().decode(Envelope.self, from: Data(text.utf8))
        else { return nil }
        return envelope.id
    }
}
