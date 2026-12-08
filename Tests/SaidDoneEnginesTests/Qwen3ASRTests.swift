import Foundation
import os
import SaidDoneCore
import Testing
@testable import SaidDoneEngines

private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "SaidDoneQwenASRTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

struct Qwen3ASRTests {
    @Test func linePumpFramesChunkedLinesAndRoutesByMonotonicID() async throws {
        let pump = LinePump()

        // Start waiters for two concurrent requests before data arrives.
        async let reply1 = pump.response(for: 1, waiting: 5)
        async let reply2 = pump.response(for: 2, waiting: 5)
        async let readyLine = pump.nextLine(waiting: 5)

        // Feed fragmented chunks where id=2 arrives BEFORE id=1, interleaved with an unkeyed ready line.
        pump.append(Data("{\"ready\":".utf8))
        pump.append(Data("true}\n{\"id\":2,\"text\":\"sec".utf8))
        pump.append(Data("ond\"}\n{\"id\":1,\"text\":\"first\"}\n".utf8))

        let (r1, r2, ready) = try await (reply1, reply2, readyLine)
        #expect(ready == #"{"ready":true}"#)
        #expect(r1 == #"{"id":1,"text":"first"}"#)
        #expect(r2 == #"{"id":2,"text":"second"}"#)
    }

    @Test func linePumpCancelsImmediatelyViaTaskCancellationHandler() async {
        let pump = LinePump()
        let start = ContinuousClock.now
        let task = Task {
            try await pump.nextLine(waiting: 60)
        }
        try? await Task.sleep(for: .milliseconds(30))
        task.cancel()
        let error = await failure { _ = try await task.value }
        #expect(error == .cancelled)
        #expect(start.duration(to: .now) < .seconds(2))

        let idStart = ContinuousClock.now
        let idTask = Task {
            try await pump.response(for: 42, waiting: 60)
        }
        try? await Task.sleep(for: .milliseconds(30))
        idTask.cancel()
        let idError = await failure { _ = try await idTask.value }
        #expect(idError == .cancelled)
        #expect(idStart.duration(to: .now) < .seconds(2))

        // Late reply for cancelled id=42 must not leak to id=43.
        pump.append(Data("{\"id\":42,\"text\":\"stale\"}\n{\"id\":43,\"text\":\"fresh\"}\n".utf8))
        let fresh = try? await pump.response(for: 43, waiting: 2)
        #expect(fresh == #"{"id":43,"text":"fresh"}"#)
    }

    @Test func runtimeRunHonorsCancellationAndTimeout() async {
        let sleepBin = URL(fileURLWithPath: "/bin/sleep")

        let cancelStart = ContinuousClock.now
        let cancelTask = Task {
            await QwenASRRuntime.run(sleepBin, ["30"], timeout: .seconds(30))
        }
        try? await Task.sleep(for: .milliseconds(50))
        cancelTask.cancel()
        let cancelResult = await cancelTask.value
        #expect(cancelResult.cancelled)
        #expect(cancelStart.duration(to: .now) < .seconds(2))

        let timeoutStart = ContinuousClock.now
        let timeoutResult = await QwenASRRuntime.run(sleepBin, ["30"], timeout: .milliseconds(120))
        #expect(timeoutResult.timedOut)
        #expect(timeoutStart.duration(to: .now) < .seconds(2))
    }

    @Test func runtimeSearchesPathForUvAndForwardsProxyEnvironment() throws {
        let dir = try temporaryDirectory()
        let fakeUV = dir.appending(path: "uv")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fakeUV)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeUV.path)

        let found = QwenASRRuntime.uvExecutable(environment: ["PATH": "\(dir.path):/usr/bin"])
        #expect(found?.standardizedFileURL.path == fakeUV.standardizedFileURL.path)

        let proxied = QwenASRRuntime.environment(base: ["PATH": "/usr/bin"], proxy: Proxy(host: "127.0.0.1", port: 7890))
        #expect(proxied["HTTP_PROXY"] == "http://127.0.0.1:7890")
        #expect(proxied["HTTPS_PROXY"] == "http://127.0.0.1:7890")
        #expect(proxied["ALL_PROXY"] == "http://127.0.0.1:7890")

        let inherited = QwenASRRuntime.environment(base: ["https_proxy": "http://proxy.local:8080"], proxy: nil)
        #expect(inherited["HTTPS_PROXY"] == "http://proxy.local:8080")
        #expect(inherited["https_proxy"] == "http://proxy.local:8080")
    }

    @Test func transcriberDeduplicatesConcurrentLoadsAndShutsDownCleanly() async throws {
        let root = try temporaryDirectory()
        let files = ModelFiles(root: root)
        let modelFolder = files.folder(.qwenASR(.qwen3_1_7B_8bit))
        try FileManager.default.createDirectory(at: modelFolder, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: modelFolder.appending(path: "config.json"))
        try Data("weights".utf8).write(to: modelFolder.appending(path: "model.safetensors"))
        try Data().write(to: modelFolder.appending(path: ".saiddone-complete"))

        let launches = OSAllocatedUnfairLock(initialState: 0)
        let transcriber = Qwen3ASRTranscriber(model: .qwen3_1_7B_8bit, files: files) { _, _, _ in
            launches.withLock { $0 += 1 }
            try await Task.sleep(for: .milliseconds(60))
            let worker = try Worker(
                executable: URL(fileURLWithPath: "/usr/bin/python3"),
                arguments: [
                    "-u", "-c",
                    """
                    import json, sys
                    print(json.dumps({"ready": True}), flush=True)
                    for line in sys.stdin:
                        req = json.loads(line)
                        print(json.dumps({"id": req["id"], "text": "echo:" + str(req["id"])}), flush=True)
                    """,
                ]
            )
            try await worker.ready(timeout: 5)
            return worker
        }

        async let first: Void = transcriber.load()
        async let second: Void = transcriber.load()
        _ = try await (first, second)
        #expect(launches.withLock { $0 } == 1, "concurrent loads must deduplicate to a single worker")

        let text = try await transcriber.transcribe(AudioSamples(samples: [Float](repeating: 0.1, count: 1_600)),
                                                    hints: RecognitionHints())
        #expect(text == "echo:1")

        await transcriber.shutdown()
    }

    @Test func workerCapturesStderrDiagnosticsAndEscalatesSigkillOnStuckShutdown() async throws {
        let failing = try Worker(
            executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-u", "-c", "import sys; sys.stderr.write('ModuleNotFoundError: mlx_audio\\n'); sys.stderr.flush(); sys.exit(1)"]
        )
        let error = await failure { try await failing.ready(timeout: 5) }
        if case let .rejected(reason) = error {
            #expect(reason.contains("ModuleNotFoundError: mlx_audio"))
        } else {
            Issue.record("expected .rejected with stderr diagnostic, got \(String(describing: error))")
        }

        // Process that ignores SIGTERM and stdin EOF must still be killed via SIGKILL after grace wait.
        let stubborn = try Worker(
            executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: [
                "-u", "-c",
                "import signal, time, json; signal.signal(signal.SIGTERM, signal.SIG_IGN); print(json.dumps({'ready': True}), flush=True); time.sleep(30)",
            ]
        )
        try await stubborn.ready(timeout: 5)
        let start = ContinuousClock.now
        await stubborn.shutdown(gracePeriod: .milliseconds(150))
        #expect(!stubborn.isRunning)
        #expect(start.duration(to: .now) < .seconds(2))
    }
}
