import AppKit
import AVFoundation
import Foundation
import SaidDoneCore
import SaidDoneEngines
import Testing
@testable import SaidDoneApp

/// Dictation, the effect layer, driven through real gestures, a real session machine, real stores and a real
/// Engines actor — everything except audio hardware and host TCC state (injected via `PermissionsModel.Probe`).
@MainActor
struct DictationFlowTests {
    private struct Harness {
        let dictation: Dictation
        let history: HistoryStore
        let dictionary: DictionaryStore
        let answers: AnswerPanel
        let settings: SettingsStore
    }

    private func makeHarness(
        folder: URL,
        probe: PermissionsModel.Probe = .fixed(microphone: .denied, accessibility: true),
        inserter: Inserter? = nil,
        recorder: Recorder? = nil
    ) -> Harness {
        let settings = SettingsStore(url: folder.appending(path: "settings.json"))
        let permissions = PermissionsModel(probe: probe)
        let library = ModelLibrary(files: ModelFiles(root: folder))
        let setup = SetupStatus(settings: settings, vault: Vault(item: nil), library: library, permissions: permissions)
        let history = HistoryStore(folder: folder.appending(path: "history"))
        let dictionary = DictionaryStore(url: folder.appending(path: "dictionary.json"))
        let resolvedInserter = inserter ?? Inserter(
            pasteboard: NSPasteboard(name: .init("DictationFlowTests-\(UUID().uuidString)")),
            isTrusted: { false }
        )
        let answers = AnswerPanel(inserter: resolvedInserter)
        let dictation = Dictation(
            settings: settings,
            vault: Vault(item: nil),
            dictionary: dictionary,
            history: history,
            engines: Engines(files: ModelFiles(root: folder)),
            recorder: recorder ?? Recorder(),
            inserter: resolvedInserter,
            answers: answers,
            setup: setup
        )
        return Harness(dictation: dictation, history: history, dictionary: dictionary, answers: answers, settings: settings)
    }

    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "SaidDoneFlowTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func aShortcutWithoutMicrophonePermissionShowsSetupNeededAndRecordsNothing() async throws {
        let folder = try temporaryFolder()
        let harness = makeHarness(folder: folder, probe: .fixed(microphone: .denied, accessibility: true))
        let dictation = harness.dictation

        let (gestures, feed) = AsyncStream.makeStream(of: Gesture.self)
        async let consumed: Void = dictation.run(gestures)
        let gesture = GestureID(raw: 1)
        feed.yield(.pressed(.dictation, gesture))
        feed.yield(.released(.dictation, gesture, held: .seconds(1)))
        await settled()

        #expect(dictation.notice == .setupNeeded(.microphoneNotAllowed))
        #expect(dictation.phase == .idle)
        #expect(await harness.history.page(HistoryQuery()).isEmpty, "a blocked recording never becomes history")
        feed.finish()
        _ = await consumed
    }

    @Test func aShortcutWithoutAccessibilityShowsAccessibilitySetupNeeded() async throws {
        let folder = try temporaryFolder()
        let harness = makeHarness(folder: folder, probe: .fixed(microphone: .authorized, accessibility: false))
        let dictation = harness.dictation

        let (gestures, feed) = AsyncStream.makeStream(of: Gesture.self)
        async let consumed: Void = dictation.run(gestures)
        let gesture = GestureID(raw: 1)
        feed.yield(.pressed(.dictation, gesture))
        feed.yield(.released(.dictation, gesture, held: .seconds(1)))
        await settled()

        #expect(dictation.notice == .setupNeeded(.accessibilityNotAllowed))
        #expect(dictation.phase == .idle)
        feed.finish()
        _ = await consumed
    }

    @Test func escapeBetweenRecordingsOnlyClosesTheAnswerPanel() async throws {
        let folder = try temporaryFolder()
        let harness = makeHarness(folder: folder)
        let dictation = harness.dictation
        harness.answers.show(question: "q", answer: "a")
        let (gestures, feed) = AsyncStream.makeStream(of: Gesture.self)
        async let consumed: Void = dictation.run(gestures)
        feed.yield(.escape)
        await settled()
        #expect(!harness.answers.isVisible)
        #expect(dictation.notice == nil)
        #expect(dictation.phase == .idle)
        feed.finish()
        _ = await consumed
    }

    @Test func retryingAnUnknownEntrySaysSo() async throws {
        let folder = try temporaryFolder()
        let harness = makeHarness(folder: folder)
        harness.dictation.retry(UUID())
        await settled()
        #expect(harness.dictation.notice == .retryUnavailable)
    }

    @Test func answerPanelInsertFallbackSurfacesCopiedNotice() async throws {
        let folder = try temporaryFolder()
        let pasteboard = NSPasteboard(name: .init("AnswerFallback-\(UUID().uuidString)"))
        let inserter = Inserter(pasteboard: pasteboard, isTrusted: { true }, hasEditableTarget: { false })
        let harness = makeHarness(folder: folder, inserter: inserter)
        harness.answers.show(question: "q", answer: "Fallback answer")
        let result = harness.answers.insert()
        #expect(result == .copied)
        #expect(!harness.answers.isVisible)
        #expect(pasteboard.string(forType: .string) == "Fallback answer")
        #expect(harness.dictation.notice == .copied)
    }

    @Test func undoLastLearnedRevertsAddedTermsAndDismissesNotice() async throws {
        let folder = try temporaryFolder()
        let harness = makeHarness(folder: folder)
        harness.dictation.learn([Correction(heard: "Verso", meant: "Vercel")])
        #expect(harness.dictionary.lexicon.terms.map(\.text) == ["Vercel"])
        #expect(harness.dictation.notice == .learned(["Vercel"]))

        harness.dictation.undoLastLearned()
        #expect(harness.dictionary.lexicon.terms.isEmpty)
        #expect(harness.dictation.notice == nil)
    }

    @Test func aiBudgetPassesRequestThroughForAskAndDictationModes() {
        let cloudSetup = EngineSetup(
            speech: SpeechSetup(.whisper(.largeV3Turbo), key: "", proxy: nil),
            ai: AISetup(.cloud(CloudPreset.deepseek.defaultEndpoint), key: "sk-test", proxy: nil)
        )
        let localSetup = EngineSetup(
            speech: SpeechSetup(.whisper(.largeV3Turbo), key: "", proxy: nil),
            ai: AISetup(.qwen(.qwen3_4B), key: "", proxy: nil)
        )

        #expect(Dictation.aiBudget(for: cloudSetup, audio: .seconds(2), request: .ask(selection: "")) == .seconds(30))
        #expect(Dictation.aiBudget(for: localSetup, audio: .seconds(2), request: .ask(selection: "hi")) == .seconds(60))
        #expect(Dictation.aiBudget(for: cloudSetup, audio: .seconds(2), request: .dictate) == .seconds(8))
        #expect(Dictation.aiBudget(for: localSetup, audio: .seconds(2), request: .dictate) == .seconds(30))
        #expect(Dictation.aiBudget(for: cloudSetup, audio: .seconds(60), request: .translate(to: .english)) == .seconds(24))
    }

    @Test func boundedShutdownCompletesWithoutDeadlockingMainActorAndEnforcesTimeout() {
        let completed = AppRoot.runBoundedShutdown(timeout: .milliseconds(500)) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(completed)

        let clock = ContinuousClock()
        let start = clock.now
        let timedOut = AppRoot.runBoundedShutdown(timeout: .milliseconds(60)) {
            try? await Task.sleep(for: .seconds(5))
        }
        let elapsed = start.duration(to: clock.now)
        #expect(!timedOut)
        #expect(elapsed < .seconds(1))
    }

    /// Effects run inside `raise`, and jobs hop actors; give the main actor a moment to drain both.
    private func settled() async {
        for _ in 0..<20 {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

extension DictationFlowTests {
    /// Retry runs the saved audio through the real pipeline again. No model is installed in the test folder, so
    /// the rerun fails with modelMissing and the entry closes as failed again — no microphone involved.
    @Test func retryingASavedEntryRerunsItAndClosesWithAFailure() async throws {
        let folder = try temporaryFolder()
        let harness = makeHarness(folder: folder)
        let job = entry()
        await harness.history.open(job, audio: speech())
        await harness.history.close(job.id, transcript: nil, outcome: .failed(.offline), retention: .forever)

        harness.dictation.retry(job.id)
        await settled()

        let row = await harness.history.entry(job.id)
        #expect(row?.outcome == .failed(.modelMissing))
        #expect(harness.dictation.phase == .idle)
    }

    private func entry() -> HistoryEntry {
        HistoryEntry(id: UUID(), created: .now, request: .dictate, app: "com.apple.TextEdit", audioSeconds: 1,
                     hasAudio: true)
    }

    private func speech() -> AudioSamples { AudioSamples(samples: [Float](repeating: 0.1, count: 16_000)) }
}
