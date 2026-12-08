import Foundation
import Hub
import os
import SaidDoneCore

private let log = Logger(subsystem: "com.saiddone.engines", category: "qwen-asr")

/// On-device Qwen3-ASR through mlx-audio. The weights already on disk are that project's MLX build, so a warm
/// Python process loads them once and transcribes each utterance. The chat model stays on its own MLX.
actor Qwen3ASRTranscriber: Transcriber, LocalEngine {
    private let model: QwenASRModel
    private let files: ModelFiles
    private var worker: Worker?

    init(model: QwenASRModel, files: ModelFiles) {
        self.model = model
        self.files = files
    }

    func load() async throws(EngineError) { _ = try await worker() }

    func transcribe(_ audio: AudioSamples, hints: RecognitionHints) async throws(EngineError) -> String {
        if worker?.isRunning == false { worker = nil }
        let url = FileManager.default.temporaryDirectory.appending(path: "SaidDone-qwen-\(UUID().uuidString).wav")
        do {
            try audio.wavData().write(to: url, options: .atomic)
            defer { try? FileManager.default.removeItem(at: url) }
            let running = try await worker()
            return try await running.transcribe(wav: url, hints: hints)
        } catch let error as EngineError {
            // The process is no longer the one this request was talking to.
            if case .badResponse = error { worker = nil }
            if case .timedOut = error { worker = nil }
            throw error
        } catch is CancellationError {
            throw .cancelled
        } catch {
            throw Task.isCancelled ? .cancelled : .badResponse
        }
    }

    private func worker() async throws(EngineError) -> Worker {
        if let worker, worker.isRunning { return worker }
        guard let weights = files.qwenASRDirectory(model) else { throw .modelMissing }
        let python: URL
        do { python = try await QwenASRRuntime.python(beside: files.root) } catch let error as EngineError {
            throw error
        } catch {
            throw .unsupported
        }
        let started: Worker
        do { started = try Worker(python: python, weights: weights) } catch {
            throw .unsupported
        }
        do { try await started.ready() } catch let error as EngineError {
            throw error
        } catch {
            throw .modelMissing
        }
        worker = started
        return started
    }

    static func download(_ model: QwenASRModel, into files: ModelFiles, endpoint: String,
                         progress: @escaping @Sendable (Double) -> Void) async throws {
        _ = try await HubApi(downloadBase: files.root, endpoint: endpoint)
            .snapshot(from: Hub.Repo(id: model.rawValue), matching: ["*.safetensors", "*.json", "*.txt"]) {
                progress($0.fractionCompleted)
            }
    }
}

// MARK: - Runtime

/// The mlx-audio install SaidDone keeps next to its model folder. Reused once `import mlx_audio.stt` works.
enum QwenASRRuntime {
    static func python(beside modelsRoot: URL) async throws -> URL {
        let root = modelsRoot.deletingLastPathComponent().appending(path: "QwenASR", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let python = root.appending(path: "venv/bin/python3")
        if FileManager.default.isExecutableFile(atPath: python.path),
           await Self.run(python, ["-c", "import mlx_audio.stt"]).status == 0 {
            return python
        }
        guard let uv = uvExecutable() else { throw EngineError.unsupported }
        let venv = root.appending(path: "venv")
        let created = await run(uv, ["venv", "--python", "3.12", venv.path])
        guard created.status == 0 else {
            log.error("uv venv failed: \(created.output, privacy: .public)")
            throw EngineError.unsupported
        }
        // Pinned to the release this worker calls. A newer mlx-audio can rename generate's arguments.
        let installed = await run(uv, ["pip", "install", "--python", python.path, "mlx-audio==0.6.8"])
        guard installed.status == 0 else {
            log.error("mlx-audio install failed: \(installed.output, privacy: .public)")
            throw EngineError.unsupported
        }
        return python
    }

    private static func uvExecutable() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [home.appending(path: ".local/bin/uv"),
                URL(fileURLWithPath: "/opt/homebrew/bin/uv"),
                URL(fileURLWithPath: "/usr/local/bin/uv")]
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Reads both pipes while the process runs, so a chatty installer cannot fill a pipe and stall.
    private static func run(_ executable: URL, _ arguments: [String]) async -> (status: Int32, output: String) {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            let collected = OSAllocatedUnfairLock(initialState: Data())
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if !chunk.isEmpty { collected.withLock { $0.append(chunk) } }
            }
            process.terminationHandler = { process in
                pipe.fileHandleForReading.readabilityHandler = nil
                let rest = pipe.fileHandleForReading.readDataToEndOfFile()
                let data = collected.withLock { (data: inout Data) -> Data in
                    data.append(rest)
                    return data
                }
                continuation.resume(returning: (process.terminationStatus, String(decoding: data, as: UTF8.self)))
            }
            do { try process.run() } catch {
                pipe.fileHandleForReading.readabilityHandler = nil
                continuation.resume(returning: (1, error.localizedDescription))
            }
        }
    }
}

// MARK: - Worker

/// One mlx-audio process. Stdout is a line of JSON per result; library logs stay on stderr.
private final class Worker: @unchecked Sendable {
    private let process: Process
    private let stdin: FileHandle
    private let lines: LinePump
    private let lock = NSLock()
    private var nextID = 0

    var isRunning: Bool { process.isRunning }

    init(python: URL, weights: URL) throws {
        let root = python.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = root.appending(path: "worker.py")
        try Data(Self.source.utf8).write(to: script, options: .atomic)
        let process = Process()
        process.executableURL = python
        process.arguments = [script.path, weights.path]
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONUNBUFFERED"] = "1"
        environment["PYTHONWARNINGS"] = "ignore"
        environment["HF_HUB_OFFLINE"] = "1"
        process.environment = environment
        let input = Pipe()
        let output = Pipe()
        let errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        // Drain stderr. Leaving it unread fills the pipe and the model stops mid-transcription.
        errors.fileHandleForReading.readabilityHandler = { handle in _ = handle.availableData }
        let lines = LinePump()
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
        self.process = process
        self.stdin = input.fileHandleForWriting
        self.lines = lines
    }

    deinit {
        if process.isRunning { process.terminate() }
    }

    func ready() async throws {
        let line = try await lines.nextLine(waiting: 180)
        let message = try JSONDecoder().decode(Message.self, from: Data(line.utf8))
        if message.ready != true { throw EngineError.modelMissing }
    }

    func transcribe(wav: URL, hints: RecognitionHints) async throws -> String {
        let id = lock.withLock { nextID += 1; return nextID }
        let request = Request(id: id, wav: wav.path, language: hints.language?.rawValue,
                              hotwords: hints.vocabulary.filter { !$0.isEmpty })
        var body = try JSONEncoder().encode(request)
        body.append(0x0A)
        try stdin.write(contentsOf: body)
        while true {
            let line = try await lines.nextLine(waiting: 120)
            guard let message = try? JSONDecoder().decode(Message.self, from: Data(line.utf8)), message.id == id else { continue }
            if let error = message.error, !error.isEmpty { throw EngineError.badResponse }
            return message.text ?? ""
        }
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
    private static let source = #"""
    import json
    import sys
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


    def main():
        real_out = sys.stdout
        sys.stdout = sys.stderr
        from mlx_audio.stt.utils import load_model

        model = load_model(sys.argv[1])
        sys.stdout = real_out
        real_out.write(json.dumps({"ready": True}) + "\n")
        real_out.flush()
        for line in sys.stdin:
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
            real_out.write(json.dumps(payload, ensure_ascii=False) + "\n")
            real_out.flush()


    if __name__ == "__main__":
        main()
    """#
}

/// Blocking reads of the worker's stdout, one line at a time, with a timeout that cannot resume twice.
private final class LinePump: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var queued: [String] = []
    private var waiters: [UUID: CheckedContinuation<String, Error>] = [:]
    private var finished = false

    func append(_ data: Data) {
        lock.lock()
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[..<newline]
            buffer.removeSubrange(...newline)
            let text = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }
            if let id = waiters.keys.first {
                let continuation = waiters.removeValue(forKey: id)!
                lock.unlock()
                continuation.resume(returning: text)
                lock.lock()
            } else {
                queued.append(text)
            }
        }
        lock.unlock()
    }

    func finish() {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for continuation in pending.values {
            continuation.resume(throwing: EngineError.badResponse)
        }
    }

    func nextLine(waiting seconds: Double) async throws -> String {
        let id = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if !queued.isEmpty {
                let line = queued.removeFirst()
                lock.unlock()
                continuation.resume(returning: line)
                return
            }
            if finished {
                lock.unlock()
                continuation.resume(throwing: EngineError.badResponse)
                return
            }
            waiters[id] = continuation
            lock.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [weak self] in
                self?.expire(id)
            }
        }
    }

    private func expire(_ id: UUID) {
        lock.lock()
        let continuation = waiters.removeValue(forKey: id)
        lock.unlock()
        continuation?.resume(throwing: EngineError.timedOut)
    }
}
