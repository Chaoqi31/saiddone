import Foundation
import SaidDoneCore
import SaidDoneEngines
import Testing
@testable import SaidDoneApp

private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "SaidDoneAppTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func speech(seconds: Double = 1) -> AudioSamples {
    AudioSamples(samples: (0..<Int(seconds * 16_000)).map { Float(sin(Double($0) * 0.05) * 0.4) })
}

private func entry(_ created: Date = .now, request: Request = .dictate) -> HistoryEntry {
    HistoryEntry(id: UUID(), created: created, request: request, app: "com.apple.TextEdit", audioSeconds: 1,
                 hasAudio: false)
}

struct HistoryStoreTests {
    @Test func aJobIsDurableBeforeItRunsAndClosesWithItsOutcome() async throws {
        let store = HistoryStore(folder: try temporaryDirectory())
        let job = entry()
        await store.open(job, audio: speech())
        let pending = try #require(await store.entry(job.id))
        #expect(pending.outcome == .pending)
        #expect(pending.hasAudio)
        #expect(FileManager.default.fileExists(atPath: store.audioURL(job.id).path))

        await store.close(job.id, transcript: "hello", outcome: .delivered("Hello.", .inserted), retention: .forever)
        let closed = try #require(await store.entry(job.id))
        #expect(closed.transcript == "hello")
        #expect(closed.outcome == .delivered("Hello.", .inserted))
    }

    @Test func retryReopensWithTheRecording() async throws {
        let store = HistoryStore(folder: try temporaryDirectory())
        let job = entry()
        await store.open(job, audio: speech(seconds: 2))
        await store.close(job.id, transcript: nil, outcome: .failed(.offline), retention: .forever)
        let (reopened, audio) = try #require(await store.reopen(job.id))
        #expect(reopened.outcome == .pending)
        #expect(abs(audio.duration - 2) < 0.1)
    }

    @Test func launchMarksInterruptedJobsAndSweepsOrphanRecordings() async throws {
        let folder = try temporaryDirectory()
        let store = HistoryStore(folder: folder)
        let job = entry()
        await store.open(job, audio: speech())
        let orphan = store.audioURL(UUID())
        try Data("x".utf8).write(to: orphan)

        let relaunched = HistoryStore(folder: folder)
        await relaunched.recover(retention: .forever)
        #expect(await relaunched.entry(job.id)?.outcome == .failed(.interrupted))
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
        #expect(FileManager.default.fileExists(atPath: relaunched.audioURL(job.id).path))
    }

    @Test func retentionDeletesOldFinishedEntriesButKeepsFailuresADay() async throws {
        let store = HistoryStore(folder: try temporaryDirectory())
        let now = Date.now
        let old = entry(now.addingTimeInterval(-2 * 86_400))
        let failed = entry(now.addingTimeInterval(-3_600))
        await store.open(old, audio: speech())
        await store.close(old.id, transcript: "a", outcome: .delivered("A", .inserted), retention: .forever)
        await store.open(failed, audio: speech())
        await store.close(failed.id, transcript: nil, outcome: .failed(.timeout), retention: .never, now: now)

        await store.prune(.day, now: now)
        #expect(await store.entry(old.id) == nil)
        #expect(!FileManager.default.fileExists(atPath: store.audioURL(old.id).path))
        #expect(await store.entry(failed.id) != nil)
    }

    @Test func searchFiltersAndPagesNewestFirst() async throws {
        let store = HistoryStore(folder: try temporaryDirectory())
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        var ids: [JobID] = []
        for index in 0..<5 {
            let job = entry(start.addingTimeInterval(Double(index)), request: index == 4 ? .ask(selection: "") : .dictate)
            ids.append(job.id)
            await store.open(job, audio: speech(seconds: 0.2))
            await store.close(job.id, transcript: "note \(index) 100%_done", outcome: .delivered("Note \(index)", .inserted),
                              retention: .forever)
        }
        #expect(await store.page(HistoryQuery(limit: 2)).map(\.id) == [ids[4], ids[3]])
        #expect(await store.page(HistoryQuery(before: start.addingTimeInterval(3), limit: 2)).map(\.id) == [ids[2], ids[1]])
        #expect(await store.page(HistoryQuery(mode: .ask)).map(\.id) == [ids[4]])
        #expect(await store.page(HistoryQuery(search: "NOTE 2")).map(\.id) == [ids[2]])
        #expect(await store.page(HistoryQuery(search: "100%_")).count == 5)
        #expect(await store.page(HistoryQuery(search: "0%x")).isEmpty)
    }

    @Test func deletingEverythingKeepsLifetimeStats() async throws {
        let store = HistoryStore(folder: try temporaryDirectory())
        let job = entry()
        await store.open(job, audio: speech())
        await store.recordUsage("hello world", spokenSeconds: 3)
        await store.deleteAll()
        #expect(await store.page(HistoryQuery()).isEmpty)
        #expect(await store.usage() == UsageStats(words: 2, dictations: 1, spokenSeconds: 3))
    }

    @Test func anUnreadableDatabaseIsSetAsideNotDeleted() async throws {
        let folder = try temporaryDirectory()
        try Data("not a database".utf8).write(to: folder.appending(path: "history.sqlite"))
        let store = HistoryStore(folder: folder)
        let job = entry()
        await store.open(job, audio: speech())
        #expect(await store.entry(job.id) != nil)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(files.contains { $0.hasSuffix(".unreadable.sqlite") })
    }
}

@MainActor
struct SettingsStoreTests {
    @Test func changesAreSavedAndReloaded() throws {
        let url = try temporaryDirectory().appending(path: "settings.json")
        let store = SettingsStore(url: url)
        store.prefs.sounds = false
        store.prefs.shortcuts.bind(.fn, to: .ask)
        let reloaded = SettingsStore(url: url)
        #expect(reloaded.prefs.sounds == false)
        #expect(reloaded.prefs.shortcuts.mode(for: .fn) == .ask)
    }

    @Test func dictionaryIsSavedAndReloaded() throws {
        let url = try temporaryDirectory().appending(path: "dictionary.json")
        let store = DictionaryStore(url: url)
        store.lexicon.add("Vercel", misheard: ["Verso"], at: .now)
        #expect(DictionaryStore(url: url).lexicon.terms.map(\.text) == ["Vercel"])
    }

    @Test func keysAreTrimmedAndEmptyKeysRemoved() {
        let vault = Vault(item: nil)
        vault.setKey("  sk-1 \n", for: "deepseek")
        #expect(vault.key("deepseek") == "sk-1")
        #expect(vault.present == ["deepseek"])
        vault.setKey(" ", for: "deepseek")
        #expect(vault.present.isEmpty)
    }
}

@MainActor
struct ModelLibraryTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "SaidDoneLibraryTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func installedFollowsTheCompletionMarker() throws {
        let root = try folder()
        let library = ModelLibrary(files: ModelFiles(root: root))
        #expect(library.installed.isEmpty)

        let model = LocalModel.whisper(.largeV3TurboCompact)
        let folder = ModelFiles(root: root).folder(model)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appending(path: ".saiddone-complete"))
        #expect(ModelLibrary(files: ModelFiles(root: root)).installed == [model])
    }

    @Test func removeDeletesTheFolderAndCancelsNothing() throws {
        let root = try folder()
        let model = LocalModel.qwen(.qwen3_1_7B)
        let folder = ModelFiles(root: root).folder(model)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appending(path: ".saiddone-complete"))

        let library = ModelLibrary(files: ModelFiles(root: root))
        library.remove(model)
        #expect(library.installed.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        library.cancel(model)  // nothing running; a no-op
        library.remove(model)  // and removing again is safe
    }

    @Test func downloadForwardsMirrorAndProxyToModelFiles() async throws {
        let root = try folder()
        let model = LocalModel.qwenASR(.qwen3_1_7B_8bit)
        let proxy = Proxy(host: "127.0.0.1", port: 7890)
        let captured = LockedBox<(LocalModel, Bool, Proxy?)?>(nil)
        let library = ModelLibrary(files: ModelFiles(root: root)) { requested, mirror, forwardedProxy, progress in
            captured.set((requested, mirror, forwardedProxy))
            progress(0.5)
            progress(1.0)
        }

        library.download(model, mirror: true, proxy: proxy)
        for _ in 0..<40 where library.isDownloading(model) {
            try? await Task.sleep(for: .milliseconds(10))
        }

        let recorded = try #require(captured.get())
        #expect(recorded.0 == model)
        #expect(recorded.1 == true)
        #expect(recorded.2 == proxy)
        #expect(library.installed.contains(model))
        #expect(library.failures[model] == nil)
    }

    @Test func refreshDetectsExternallyInstalledModelsReadOnly() throws {
        let root = try folder()
        let files = ModelFiles(root: root)
        let library = ModelLibrary(files: files)
        #expect(library.installed.isEmpty)

        let model = LocalModel.whisper(.largeV3TurboCompact)
        let modelFolder = files.folder(model)
        try FileManager.default.createDirectory(at: modelFolder, withIntermediateDirectories: true)
        try Data().write(to: modelFolder.appending(path: ".saiddone-complete"))

        library.refresh()
        #expect(library.installed == [model])
    }
}

private final class LockedBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func set(_ newValue: T) { lock.withLock { value = newValue } }
}

import AppKit
import ApplicationServices

/// Only meaningful where Accessibility is not granted, so paste degrades to the clipboard: on a trusted machine
/// insert would synthesize a real ⌘V into whatever is frontmost.
@Suite(.enabled(if: !AXIsProcessTrusted()))
@MainActor
struct AnswerPanelTests {
    @Test func insertPutsTheAnswerOnTheClipboardAndCloses() {
        let panel = AnswerPanel(inserter: Inserter())
        panel.show(question: "q", answer: "Swift 6.2, with sources.")
        #expect(panel.isVisible)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        panel.insert()
        #expect(!panel.isVisible)
        #expect(pasteboard.string(forType: .string) == "Swift 6.2, with sources.")
    }

    @Test func copyKeepsThePanelOpen() {
        let panel = AnswerPanel(inserter: Inserter())
        panel.show(question: "q", answer: "text")
        NSPasteboard.general.clearContents()
        panel.copy()
        #expect(panel.isVisible)
        #expect(NSPasteboard.general.string(forType: .string) == "text")
    }

    @Test func actingWithNothingShownChangesNothing() {
        let panel = AnswerPanel(inserter: Inserter())
        panel.insert()
        panel.copy()
        panel.close()
        #expect(!panel.isVisible)
    }
}

/// Same trust gate: without Accessibility nothing is ever typed into other apps, and reading a selection must not
/// leak the clipboard as if it were selected text.
@Suite(.enabled(if: !AXIsProcessTrusted()))
@MainActor
struct InserterTests {
    @Test func pastingWithoutAccessibilityLeavesTheTextOnTheClipboard() {
        NSPasteboard.general.clearContents()
        let result = Inserter().paste("pasted text")
        #expect(result == .copied)
        #expect(NSPasteboard.general.string(forType: .string) == "pasted text")
    }

    @Test func readingASelectionWithoutAccessibilityReturnsNothing() async {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("clipboard content", forType: .string)
        let selected = await Inserter().selectedText()
        #expect(selected.isEmpty, "the clipboard must never pass for a selection")
        #expect(NSPasteboard.general.string(forType: .string) == "clipboard content")
    }

    @Test func aSnapshotRestoresEveryTypeOfEveryItem() {
        let pasteboard = NSPasteboard.general
        let item = NSPasteboardItem()
        item.setString("hello", forType: .string)
        item.setString("public.rtf", forType: .rtf)
        item.setData(Data([1, 2, 3]), forType: .tiff)
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
        let snapshot = PasteboardSnapshot(pasteboard)

        pasteboard.clearContents()
        pasteboard.setString("replaced", forType: .string)
        snapshot.restore(to: pasteboard)
        let restored = pasteboard.pasteboardItems?.first
        #expect(restored?.string(forType: .string) == "hello")
        #expect(restored?.string(forType: .rtf) == "public.rtf")
        #expect(restored?.data(forType: .tiff) == Data([1, 2, 3]))
    }
}

/// Random store interleavings: opens, closes, retries, recoveries and prunes in any order. Whatever happens,
/// the page stays newest-first with no duplicates, and a closed entry keeps the outcome it was closed with.
/// Seeded, so a failure replays.
struct HistoryStorePropertyTests {
    private struct LCG: RandomNumberGenerator {
        var state: UInt64
        init(seed: UInt64) { state = seed &* 6364136223846793005 &+ 1442695040888963407 }
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state
        }
    }

    @Test(arguments: Array(0..<12))
    func randomOperationsKeepTheStoreConsistent(seed: UInt64) async throws {
        var rng = LCG(seed: seed &+ 1)
        let store = HistoryStore(folder: try temporaryDirectory())
        var next = 0
        var expected: [JobID: (transcript: String?, outcome: Outcome)] = [:]
        var violation: String?

        for step in 0..<120 {
            switch rng.next() % 6 {
            case 0:
                next += 1
                let job = entry(.now.addingTimeInterval(Double(next)), request: .dictate)
                await store.open(job, audio: speech(seconds: 0.2))
                expected[job.id] = (nil, .pending)
            case 1:
                if let id = expected.randomElement(using: &rng)?.key, expected[id]?.outcome == .pending {
                    await store.close(id, transcript: "note \(id)",
                                      outcome: .delivered("Note.", .inserted), retention: .forever)
                    expected[id] = ("note \(id)", .delivered("Note.", .inserted))
                }
            case 2:
                if let id = expected.randomElement(using: &rng)?.key, expected[id]?.outcome == .failed(.interrupted) {
                    _ = await store.reopen(id)
                    expected[id] = (expected[id]?.transcript, .pending)
                }
            case 3:
                _ = await store.page(HistoryQuery())
            case 4:
                if rng.next() % 5 == 0 {
                    await store.deleteAll()
                    expected.removeAll()
                }
            default:
                await store.prune(.day)
            }

            let page = await store.page(HistoryQuery(limit: 500))
            let ids = page.map(\.id)
            if Set(ids).count != ids.count { violation = "duplicate rows \(ids)" }
            let created = page.map(\.created)
            if zip(created, created.dropFirst()).contains(where: { $0 < $1 }) { violation = "not newest-first" }
            for row in page {
                if let want = expected[row.id], want.outcome != .pending, row.outcome != want.outcome {
                    violation = "row \(row.id) is \(row.outcome), closed as \(want.outcome)"
                }
            }
            if let violation {
                #expect(Bool(false), "seed \(seed) step \(step): \(violation)")
                return
            }
        }
        #expect(Bool(true))
    }
}
