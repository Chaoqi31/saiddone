import AppKit
import AVFoundation
import Foundation
import os
import SaidDoneCore
import SaidDoneEngines
import Testing
@testable import SaidDoneApp

@MainActor
struct ConcurrencyRegressionTests {
    private final class ControllableBackend: RecorderBackend, @unchecked Sendable {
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

        var startCallCount: Int { state.withLock { $0.startCalls } }
        var pendingCount: Int { state.withLock { $0.pendingStarts.count } }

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

    private struct Harness {
        let dictation: Dictation
        let recorder: Recorder
        let backend: ControllableBackend
        let history: HistoryStore
        let settings: SettingsStore
    }

    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "SaidDoneConcurrencyTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeReadyHarness(folder: URL, inserter: Inserter? = nil) throws -> Harness {
        let files = ModelFiles(root: folder)
        let modelFolder = files.folder(.whisper(.largeV3TurboCompact))
        try FileManager.default.createDirectory(at: modelFolder, withIntermediateDirectories: true)
        try Data().write(to: modelFolder.appending(path: ".saiddone-complete"))

        let settings = SettingsStore(url: folder.appending(path: "settings.json"))
        settings.prefs.speech = .whisper(.largeV3TurboCompact)
        settings.prefs.ai = .cloud(CloudEndpoint(vendor: "ollama", baseURL: URL(string: "http://127.0.0.1:1/v1")!, model: "test"))
        settings.prefs.sounds = false
        settings.prefs.muteWhileRecording = false

        let permissions = PermissionsModel(probe: .fixed(microphone: .authorized, accessibility: true))
        let library = ModelLibrary(files: files)
        let vault = Vault(item: nil)
        let setup = SetupStatus(settings: settings, vault: vault, library: library, permissions: permissions)
        let history = HistoryStore(folder: folder.appending(path: "history"))
        let dictionary = DictionaryStore(url: folder.appending(path: "dictionary.json"))
        let backend = ControllableBackend()
        let recorder = Recorder(backend: backend, isAuthorized: { true }, observeDevices: false)
        let resolvedInserter = inserter ?? Inserter(
            pasteboard: NSPasteboard(name: .init("ConcurrencyTests-\(UUID().uuidString)")),
            isTrusted: { false }
        )
        let answers = AnswerPanel(inserter: resolvedInserter)
        let dictation = Dictation(
            settings: settings,
            vault: vault,
            dictionary: dictionary,
            history: history,
            engines: Engines(files: files),
            recorder: recorder,
            inserter: resolvedInserter,
            answers: answers,
            setup: setup
        )
        return Harness(dictation: dictation, recorder: recorder, backend: backend, history: history, settings: settings)
    }

    private func speechBuffer(seconds: Double = 1.0) throws -> AVAudioPCMBuffer {
        let count = AVAudioFrameCount(seconds * 16_000)
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count))
        buffer.frameLength = count
        if let ptr = buffer.floatChannelData?[0] {
            for i in 0..<Int(count) {
                ptr[i] = Float(sin(Double(i) * 0.05) * 0.4)
            }
        }
        return buffer
    }

    private func freshPasteboard() -> NSPasteboard {
        let pb = NSPasteboard(name: .init("ConcurrencyPB-\(UUID().uuidString)"))
        pb.clearContents()
        return pb
    }

    private func setConcealed(_ text: String, on pb: NSPasteboard) {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setData(Data(), forType: PasteboardSnapshot.concealedType)
        pb.clearContents()
        pb.writeObjects([item])
    }

    private func waitUntil(timeoutMs: Int = 1_000, _ condition: () -> Bool) async {
        let steps = max(1, timeoutMs / 5)
        for _ in 0..<steps {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: - Bug 1: SingleActiveRecorderMode (Zombie live mic)

    @Test func discardBeforeStartTaskRunsNeverOpensZombieLiveMic() async throws {
        let harness = try makeReadyHarness(folder: try temporaryFolder())

        // Start and immediately cancel in the same MainActor turn before begin's Task runs.
        harness.dictation.start(.dictation)
        harness.dictation.cancel()

        for _ in 0..<10 {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }

        #expect(harness.backend.startCallCount == 0, "stale start task must not call recorder.start after discard")
        #expect(harness.recorder.state == .idle)
        #expect(!harness.recorder.isRecording)
        #expect(harness.dictation.phase == .idle)
    }

    @Test func discardWhileBackendStartingNeverLeavesZombieLiveMic() async throws {
        let harness = try makeReadyHarness(folder: try temporaryFolder())

        harness.dictation.start(.dictation)
        await waitUntil { harness.backend.pendingCount == 1 }
        #expect(harness.recorder.state == .starting(.recording))

        harness.dictation.cancel()
        #expect(harness.recorder.state == .idle)

        harness.backend.resolveNext(with: .started)
        for _ in 0..<10 {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }

        #expect(harness.recorder.state == .idle)
        #expect(!harness.recorder.isRecording)
        #expect(harness.dictation.phase == .idle)
    }

    // MARK: - Bug 2: NoLostFinishedSpeech (Mic disconnect mid-recording)

    @Test func captureLostPreservesCapturedSpeechForDictationEnd() async throws {
        let harness = try makeReadyHarness(folder: try temporaryFolder())

        harness.dictation.start(.dictation)
        await waitUntil { harness.backend.pendingCount == 1 }
        let startCall = try #require(harness.backend.resolveNext(with: .started))
        await waitUntil { harness.recorder.state == .recording }

        startCall.capture.append(try speechBuffer(seconds: 1.0))

        // Simulate microphone vanishing mid-recording after route recovery fails.
        startCall.onCaptureLost(startCall.generation)

        await waitUntil(timeoutMs: 2_000) {
            harness.dictation.phase == .idle && harness.dictation.notice != nil
        }

        #expect(harness.dictation.notice != .nothingHeard, "captured speech must never be dropped on mic disconnect")
        let entries = await harness.history.page(HistoryQuery())
        #expect(entries.count == 1, "finished speech from mic disconnect must persist a durable history entry")
        #expect(entries.first?.hasAudio == true)
        #expect((entries.first?.audioSeconds ?? 0) > 0.5)
    }

    @Test func recorderPreservesSamplesAcrossCaptureLostUntilStop() async throws {
        let backend = ControllableBackend()
        let recorder = Recorder(backend: backend, isAuthorized: { true }, observeDevices: false)

        let startTask = Task { try await recorder.start(.automatic) }
        await waitUntil { backend.pendingCount == 1 }
        let call = try #require(backend.resolveNext(with: .started))
        _ = try await startTask.value

        call.capture.append(try speechBuffer(seconds: 0.5))

        var harvested: AudioSamples?
        recorder.onCaptureLost = {
            harvested = recorder.stop()
        }
        call.onCaptureLost(call.generation)
        await waitUntil { harvested != nil }

        #expect(recorder.state == .idle)
        #expect(harvested != nil && !harvested!.isEffectivelySilent, "harvested samples must preserve captured speech")
        #expect((harvested?.samples.count ?? 0) >= 4_000)
        #expect(recorder.stop().samples.isEmpty, "subsequent stop() must not return stale samples")
    }

    // MARK: - Bug 3: CancelledJobNeverStarts (Esc during async Ask end suspension)

    @Test func cancelDuringAskSelectionSuspensionDropsJobWithoutStarting() async throws {
        let pb = freshPasteboard()
        let inserter = Inserter(
            pasteboard: pb,
            isTrusted: { true },
            readSelection: { Inserter.SelectionProbe(rangeLength: nil, text: nil) },
            sendCopy: {}
        )
        let harness = try makeReadyHarness(folder: try temporaryFolder(), inserter: inserter)

        harness.dictation.start(.ask)
        await waitUntil { harness.backend.pendingCount == 1 }
        let call = try #require(harness.backend.resolveNext(with: .started))
        await waitUntil { harness.recorder.state == .recording }

        call.capture.append(try speechBuffer(seconds: 1.0))

        // Finish recording while Ask selection probe is still polling in `selectedText()`.
        harness.dictation.finish()
        #expect(harness.dictation.isBusy)

        // Immediately cancel via Esc before `pendingSelection.value` resolves.
        harness.dictation.cancel()

        await waitUntil(timeoutMs: 1_500) { !harness.dictation.isBusy }
        #expect(harness.dictation.phase == .idle)
        #expect(await harness.history.page(HistoryQuery()).isEmpty, "cancelled saving job must never start or open history")
    }

    // MARK: - Bugs 4 & 5: Inserter.selectedText() vs paste() restore window & user Cmd+C

    @Test func selectedTextDuringPasteWindowFlushesRestoreAndNeverLeaksOrLosesConcealedClipboard() async throws {
        let pb = freshPasteboard()
        setConcealed("top-secret-password", on: pb)

        let inserter = Inserter(
            pasteboard: pb,
            isTrusted: { true },
            hasEditableTarget: { true },
            directInsert: { _ in false },
            readSelection: { Inserter.SelectionProbe(rangeLength: nil, text: nil) },
            sendPaste: {},
            sendCopy: {},
            restoreGraceAfterRead: .milliseconds(80),
            restoreFallbackDelay: .milliseconds(400)
        )

        // Start a clipboard paste with a 400ms fallback window (target has not read yet).
        #expect(inserter.paste("first dictation") == .pasted)

        // Immediately enter Ask selection fallback with nothing selected (target ignores Cmd+C).
        let selected = await inserter.selectedText()
        #expect(selected.isEmpty, "selectedText must never mistake flushed original clipboard for a selection")

        // Wait past original fallback window; pre-paste concealed clipboard must remain intact.
        try await Task.sleep(for: .milliseconds(150))
        let item = pb.pasteboardItems?.first
        #expect(item?.string(forType: .string) == "top-secret-password")
        #expect(item?.data(forType: PasteboardSnapshot.concealedType) == Data())
    }

    @Test func selectedTextDuringPasteWindowWithTargetSelectionRestoresConcealedOriginal() async throws {
        let pb = freshPasteboard()
        setConcealed("top-secret-password", on: pb)

        let inserter = Inserter(
            pasteboard: pb,
            isTrusted: { true },
            hasEditableTarget: { true },
            directInsert: { _ in false },
            readSelection: { Inserter.SelectionProbe(rangeLength: nil, text: nil) },
            sendPaste: { _ = pb.string(forType: .string) },
            sendCopy: {
                pb.clearContents()
                pb.setString("highlighted text", forType: .string)
            },
            restoreGraceAfterRead: .milliseconds(120),
            restoreFallbackDelay: .milliseconds(400)
        )

        #expect(inserter.paste("first dictation") == .pasted)
        let selected = await inserter.selectedText()
        #expect(selected == "highlighted text")

        try await Task.sleep(for: .milliseconds(180))
        let item = pb.pasteboardItems?.first
        #expect(item?.string(forType: .string) == "top-secret-password")
        #expect(item?.data(forType: PasteboardSnapshot.concealedType) == Data())
    }

    @Test func backToBackPasteInterruptingAskProbePreservesConcealedOriginal() async throws {
        let pb = freshPasteboard()
        setConcealed("pre-burst-secret", on: pb)

        var received: [String] = []
        var inserter: Inserter!
        inserter = Inserter(
            pasteboard: pb,
            isTrusted: { true },
            hasEditableTarget: { true },
            directInsert: { _ in false },
            readSelection: { Inserter.SelectionProbe(rangeLength: nil, text: nil) },
            sendPaste: {
                if let text = pb.string(forType: .string) { received.append(text) }
            },
            sendCopy: {
                // Target answers Cmd+C first, then a second paste arrives before selectedText() wakes to restore.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(10))
                    pb.clearContents()
                    pb.setString("transient selection", forType: .string)
                    #expect(inserter.paste("p2") == .pasted)
                }
            },
            restoreGraceAfterRead: .milliseconds(60),
            restoreFallbackDelay: .milliseconds(250)
        )

        #expect(inserter.paste("p1") == .pasted)
        let askResult = await inserter.selectedText()
        #expect(askResult.isEmpty, "paste() invalidating an in-flight Ask probe must abort it cleanly")
        #expect(received == ["p1", "p2"])

        try await Task.sleep(for: .milliseconds(140))
        let item = pb.pasteboardItems?.first
        #expect(item?.string(forType: .string) == "pre-burst-secret")
        #expect(item?.data(forType: PasteboardSnapshot.concealedType) == Data())
    }

    @Test func userMidGraceCopySurvivesOverlappingAskProbe() async throws {
        let pb = freshPasteboard()
        setConcealed("stale-original", on: pb)

        let inserter = Inserter(
            pasteboard: pb,
            isTrusted: { true },
            hasEditableTarget: { true },
            directInsert: { _ in false },
            readSelection: { Inserter.SelectionProbe(rangeLength: nil, text: nil) },
            sendPaste: { _ = pb.string(forType: .string) },
            sendCopy: {
                pb.clearContents()
                pb.setString("selected text", forType: .string)
            },
            restoreGraceAfterRead: .milliseconds(120),
            restoreFallbackDelay: .milliseconds(400)
        )

        #expect(inserter.paste("dictated") == .pasted)
        // User copies new text mid-grace before Ask probe starts.
        pb.clearContents()
        pb.setString("user copied link", forType: .string)

        let selected = await inserter.selectedText()
        #expect(selected == "selected text")

        try await Task.sleep(for: .milliseconds(180))
        #expect(pb.string(forType: .string) == "user copied link", "user Cmd+C must never be clobbered by stale pre-copy snapshot")
    }

    @Test func concealedPasswordWrittenDuringAskPollIsNeitherLeakedNorClobbered() async throws {
        let pb = freshPasteboard()
        pb.setString("before-ask", forType: .string)

        let inserter = Inserter(
            pasteboard: pb,
            isTrusted: { true },
            readSelection: { Inserter.SelectionProbe(rangeLength: nil, text: nil) },
            sendCopy: {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(15))
                    let secret = NSPasteboardItem()
                    secret.setString("1password-token", forType: .string)
                    secret.setData(Data(), forType: PasteboardSnapshot.concealedType)
                    pb.clearContents()
                    pb.writeObjects([secret])
                }
            }
        )

        let selected = await inserter.selectedText()
        #expect(selected.isEmpty, "a ConcealedType item must never be returned as Ask selection")
        let item = pb.pasteboardItems?.first
        #expect(item?.string(forType: .string) == "1password-token")
        #expect(item?.data(forType: PasteboardSnapshot.concealedType) == Data())
    }

    // MARK: - Bug 6: HistoryStore.close / reopen concurrent audio save race

    @Test func concurrentCloseAndReopenWaitForSameInFlightAudioSave() async throws {
        let store = HistoryStore(folder: try temporaryFolder())
        let samples = AudioSamples(samples: (0..<48_000).map { Float(sin(Double($0) * 0.05) * 0.4) })

        for _ in 0..<8 {
            let job = HistoryEntry(
                id: UUID(),
                created: .now,
                request: .dictate,
                app: "com.apple.TextEdit",
                audioSeconds: samples.duration,
                hasAudio: false
            )
            await store.openPendingWithAudio(job, audio: samples)

            // Race close() and reopen() concurrently while audio encoding is in-flight.
            async let closing: Void = store.close(job.id, transcript: nil, outcome: .failed(.offline), retention: .forever)
            async let reopening = store.reopen(job.id)
            _ = await closing
            let reopened = await reopening

            let pair = try #require(reopened, "concurrent reopen must await in-flight audio save rather than failing retryUnavailable")
            #expect(pair.entry.hasAudio)
            #expect(pair.audio.duration > 2.5)
        }
    }
}
