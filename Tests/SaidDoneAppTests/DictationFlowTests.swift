import Foundation
import SaidDoneCore
import SaidDoneEngines
import Testing
@testable import SaidDoneApp

/// Dictation, the effect layer, driven through real gestures, a real session machine, real stores and a real
/// Engines actor — everything except audio hardware. The microphone is never authorized in a test process, which
/// makes the blocked-recording path deterministic.
@MainActor
struct DictationFlowTests {
    private func makeDictation(folder: URL) -> Dictation {
        let settings = SettingsStore(url: folder.appending(path: "settings.json"))
        let permissions = PermissionsModel()
        let library = ModelLibrary(files: ModelFiles(root: folder))
        let setup = SetupStatus(settings: settings, vault: Vault(item: nil), library: library, permissions: permissions)
        let inserter = Inserter()
        return Dictation(settings: settings, vault: Vault(item: nil), dictionary: DictionaryStore(url: folder.appending(path: "dictionary.json")),
                         history: HistoryStore(folder: folder.appending(path: "history")),
                         engines: Engines(files: ModelFiles(root: folder)),
                         recorder: Recorder(), inserter: inserter, answers: AnswerPanel(inserter: inserter), setup: setup)
    }

    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "SaidDoneFlowTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func aShortcutWithoutMicrophonePermissionShowsSetupNeededAndRecordsNothing() async throws {
        let folder = try temporaryFolder()
        let dictation = makeDictation(folder: folder)
        let history = HistoryStore(folder: folder.appending(path: "history"))

        let (gestures, feed) = AsyncStream.makeStream(of: Gesture.self)
        async let consumed: Void = dictation.run(gestures)
        let gesture = GestureID(raw: 1)
        feed.yield(.pressed(.dictation, gesture))
        feed.yield(.released(.dictation, gesture, held: .seconds(1)))
        await settled()

        #expect(dictation.notice == .setupNeeded(.microphoneNotAllowed))
        #expect(dictation.phase == .idle)
        #expect(await history.page(HistoryQuery()).isEmpty, "a blocked recording never becomes history")
        feed.finish()
        _ = await consumed
    }

    @Test func escapeBetweenRecordingsOnlyClosesTheAnswerPanel() async throws {
        let folder = try temporaryFolder()
        let dictation = makeDictation(folder: folder)
        let (gestures, feed) = AsyncStream.makeStream(of: Gesture.self)
        async let consumed: Void = dictation.run(gestures)
        feed.yield(.escape)
        await settled()
        #expect(dictation.notice == nil)
        #expect(dictation.phase == .idle)
        feed.finish()
        _ = await consumed
    }

    @Test func retryingAnUnknownEntrySaysSo() async throws {
        let folder = try temporaryFolder()
        let dictation = makeDictation(folder: folder)
        dictation.retry(UUID())
        await settled()
        #expect(dictation.notice == .retryUnavailable)
    }

    /// Effects run inside `raise`, and jobs hop actors; give the main actor a moment to drain both.
    private func settled() async {
        for _ in 0..<20 {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}
