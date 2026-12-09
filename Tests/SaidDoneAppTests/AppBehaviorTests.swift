import AppKit
import AVFoundation
import Foundation
import os
import SaidDoneCore
import SaidDoneEngines
import Testing
@testable import SaidDoneApp

@MainActor
struct PermissionsModelTests {
    @Test func injectedProbeReflectsPermissionsWithoutPollingOrHostTCC() {
        let state = OSAllocatedUnfairLock(initialState: (mic: AVAuthorizationStatus.denied, ax: false, globe: false))
        let probe = PermissionsModel.Probe(
            microphone: { state.withLock { $0.mic } },
            accessibility: { state.withLock { $0.ax } },
            globeKeyFree: { state.withLock { $0.globe } },
            requestMicrophone: { true },
            promptAccessibility: { state.withLock { $0.ax } },
            openSettings: { _ in },
            openKeyboardSettings: {},
            pollAccessibility: false
        )
        let model = PermissionsModel(probe: probe)
        #expect(model.microphone == .denied)
        #expect(!model.accessibility)
        #expect(!model.globeKeyFree)

        state.withLock { $0 = (.authorized, true, true) }
        model.refresh()
        #expect(model.microphone == .authorized)
        #expect(model.accessibility)
        #expect(model.globeKeyFree)
    }

    @Test func requestAccessibilityDoesNotOpenSettingsOnTopOfFirstSystemPrompt() {
        let log = OSAllocatedUnfairLock(initialState: [String]())
        let probe = PermissionsModel.Probe(
            microphone: { .authorized },
            accessibility: { false },
            globeKeyFree: { true },
            requestMicrophone: { true },
            promptAccessibility: {
                log.withLock { $0.append("prompt") }
                return false
            },
            openSettings: { anchor in
                log.withLock { $0.append("open:\(anchor)") }
            },
            openKeyboardSettings: {},
            pollAccessibility: false
        )
        let model = PermissionsModel(probe: probe)

        model.requestAccessibility()
        #expect(log.withLock { $0 } == ["prompt"])

        model.requestAccessibility()
        #expect(log.withLock { $0 } == ["prompt", "open:Privacy_Accessibility"])
    }

    @Test func requestMicrophoneRequestsOnceThenOpensSettingsIfStillDenied() async {
        let state = OSAllocatedUnfairLock(initialState: (mic: AVAuthorizationStatus.notDetermined, events: [String]()))
        let probe = PermissionsModel.Probe(
            microphone: { state.withLock { $0.mic } },
            accessibility: { true },
            globeKeyFree: { true },
            requestMicrophone: {
                state.withLock {
                    $0.events.append("request")
                    $0.mic = .denied
                }
                return false
            },
            promptAccessibility: { true },
            openSettings: { anchor in
                state.withLock { $0.events.append("open:\(anchor)") }
            },
            openKeyboardSettings: {},
            pollAccessibility: false
        )
        let model = PermissionsModel(probe: probe)
        await model.requestMicrophone()
        #expect(state.withLock { $0.events } == ["request", "open:Privacy_Microphone"])
    }
}

struct BrowserSiteTests {
    private final class MockAXNode {
        let url: Any?
        let document: Any?
        var parent: MockAXNode?
        var window: MockAXNode?

        init(url: Any? = nil, document: Any? = nil, parent: MockAXNode? = nil, window: MockAXNode? = nil) {
            self.url = url
            self.document = document
            self.parent = parent
            self.window = window
        }
    }

    @Test func httpURLParsesCFURLURLAndString() {
        let cfURL = CFURLCreateWithString(kCFAllocatorDefault, "https://github.com/Chaoqi31/saiddone" as CFString, nil)!
        #expect(BrowserSite.httpURL(from: cfURL) == "https://github.com/Chaoqi31/saiddone")
        #expect(BrowserSite.httpURL(from: URL(string: "http://example.com/path")!) == "http://example.com/path")
        #expect(BrowserSite.httpURL(from: "https://gist.github.com/a/b") == "https://gist.github.com/a/b")
        #expect(BrowserSite.httpURL(from: "about:blank") == nil)
        #expect(BrowserSite.httpURL(from: URL(string: "file:///tmp/a.html")!) == nil)
        #expect(BrowserSite.httpURL(from: 42) == nil)
    }

    @Test func findURLWalksParentsToAXWebAreaWithCFURL() {
        let cfURL = CFURLCreateWithString(kCFAllocatorDefault, "https://github.com/Chaoqi31/saiddone/pulls" as CFString, nil)!
        let webArea = MockAXNode(url: cfURL)
        var node = webArea
        for _ in 0..<8 {
            node = MockAXNode(parent: node)
        }
        let focused = MockAXNode(parent: node)

        let found = BrowserSite.findURL(
            startingAt: focused,
            urlValue: { $0.url },
            documentValue: { $0.document },
            parent: { $0.parent },
            window: { $0.window }
        )
        #expect(found == "https://github.com/Chaoqi31/saiddone/pulls")
    }

    @Test func findURLWalksPastBlankIframeAndFallsBackToWindowBeyondMaxDepth() {
        let outerWeb = MockAXNode(url: "https://mail.google.com/mail/u/0/#inbox")
        let innerWeb = MockAXNode(url: "about:blank", parent: outerWeb)
        let editor = MockAXNode(parent: innerWeb)
        let iframeFound = BrowserSite.findURL(
            startingAt: editor,
            urlValue: { $0.url },
            documentValue: { $0.document },
            parent: { $0.parent },
            window: { $0.window }
        )
        #expect(iframeFound == "https://mail.google.com/mail/u/0/#inbox")

        let window = MockAXNode(document: "https://docs.swift.org/swift-book/")
        var deep = MockAXNode()
        for _ in 0..<15 {
            deep = MockAXNode(parent: deep)
        }
        deep.window = window
        let fallbackFound = BrowserSite.findURL(
            startingAt: deep,
            urlValue: { $0.url },
            documentValue: { $0.document },
            parent: { $0.parent },
            window: { $0.window }
        )
        #expect(fallbackFound == "https://docs.swift.org/swift-book/")
    }

    @Test func browserSiteWakesManualAXForDormantChromiumAndSkipsNonBrowsers() {
        let webArea = MockAXNode(url: "https://github.com/Chaoqi31/saiddone")
        let dormantInput = MockAXNode(parent: webArea)

        var manualAXEnabled = false
        var wakeCalls = 0
        let wokenURL = BrowserSite.url(
            frontmost: "com.google.Chrome",
            isTrusted: { true },
            focusedElement: {
                Inserter.focusedElementEnablingManualAXIfNeeded(
                    readFocused: { manualAXEnabled ? dormantInput : nil },
                    isUsable: { _ in false },
                    enableManualAX: {
                        wakeCalls += 1
                        manualAXEnabled = true
                    }
                )
            },
            urlValue: { $0.url },
            documentValue: { $0.document },
            parent: { $0.parent },
            window: { $0.window }
        )
        #expect(wokenURL == "https://github.com/Chaoqi31/saiddone")
        #expect(wakeCalls == 1)

        var alreadyAwakeWakeCalls = 0
        let awakeNode = Inserter.focusedElementEnablingManualAXIfNeeded(
            readFocused: { dormantInput },
            isUsable: { _ in true },
            enableManualAX: { alreadyAwakeWakeCalls += 1 }
        )
        #expect(awakeNode === dormantInput)
        #expect(alreadyAwakeWakeCalls == 0)

        var skippedFocusedCalls = 0
        #expect(BrowserSite.url(
            frontmost: "com.apple.TextEdit",
            isTrusted: { true },
            focusedElement: { () -> MockAXNode? in
                skippedFocusedCalls += 1
                return dormantInput
            },
            urlValue: { $0.url },
            documentValue: { $0.document },
            parent: { $0.parent },
            window: { $0.window }
        ) == nil)
        #expect(BrowserSite.url(
            frontmost: "com.google.Chrome",
            isTrusted: { false },
            focusedElement: { () -> MockAXNode? in
                skippedFocusedCalls += 1
                return dormantInput
            },
            urlValue: { $0.url },
            documentValue: { $0.document },
            parent: { $0.parent },
            window: { $0.window }
        ) == nil)
        #expect(skippedFocusedCalls == 0)
    }
}

@MainActor
struct InserterBehaviorTests {
    private func freshPasteboard() -> NSPasteboard {
        let pb = NSPasteboard(name: .init("SaidDoneInserterTests-\(UUID().uuidString)"))
        pb.clearContents()
        return pb
    }

    @Test func nonEditableFocusFallsBackToCopiedWithoutSendingPaste() {
        let pb = freshPasteboard()
        var pastedCount = 0
        let inserter = Inserter(
            pasteboard: pb,
            isTrusted: { true },
            hasEditableTarget: { false },
            sendPaste: { pastedCount += 1 }
        )

        let result = inserter.paste("don't swallow me")
        #expect(result == .copied)
        #expect(pastedCount == 0)
        #expect(pb.string(forType: .string) == "don't swallow me")
        #expect(pb.data(forType: PasteboardSnapshot.transientType) == nil)
    }

    @Test func editableRoleClassificationDistinguishesEditorsFromFinderAndPDF() {
        #expect(Inserter.isEditableElement(role: "AXTextField", subrole: nil, editableFlag: nil, valueSettable: false, selectedTextSettable: false))
        #expect(Inserter.isEditableElement(role: "AXTextArea", subrole: nil, editableFlag: nil, valueSettable: false, selectedTextSettable: false))
        #expect(Inserter.isEditableElement(role: "AXGroup", subrole: nil, editableFlag: true, valueSettable: false, selectedTextSettable: false))
        #expect(Inserter.isEditableElement(role: "AXWebArea", subrole: nil, editableFlag: true, valueSettable: false, selectedTextSettable: false))
        #expect(Inserter.isEditableElement(role: "AXCustomControl", subrole: nil, editableFlag: nil, valueSettable: true, selectedTextSettable: false))

        #expect(!Inserter.isEditableElement(role: "AXOutline", subrole: nil, editableFlag: nil, valueSettable: true, selectedTextSettable: false))
        #expect(!Inserter.isEditableElement(role: "AXScrollArea", subrole: nil, editableFlag: nil, valueSettable: false, selectedTextSettable: false))
        #expect(!Inserter.isEditableElement(role: "AXStaticText", subrole: nil, editableFlag: nil, valueSettable: false, selectedTextSettable: false))
        #expect(!Inserter.isEditableElement(role: "AXWebArea", subrole: nil, editableFlag: false, valueSettable: false, selectedTextSettable: false))
        #expect(!Inserter.isEditableElement(role: "AXSlider", subrole: nil, editableFlag: nil, valueSettable: true, selectedTextSettable: false))
        #expect(!Inserter.isEditableElement(role: "AXButton", subrole: nil, editableFlag: nil, valueSettable: false, selectedTextSettable: false))
    }

    @Test func rapidBackToBackPastesPreserveOriginalClipboardAndMarkRestoredEntry() async throws {
        let pb = freshPasteboard()
        pb.setString("user original clipboard", forType: .string)

        var received: [String] = []
        let inserter = Inserter(
            pasteboard: pb,
            isTrusted: { true },
            hasEditableTarget: { true },
            sendPaste: {
                if let text = pb.string(forType: .string) { received.append(text) }
            },
            restoreGraceAfterRead: .milliseconds(80),
            restoreFallbackDelay: .milliseconds(300)
        )

        #expect(inserter.paste("first utterance") == .pasted)
        try await Task.sleep(for: .milliseconds(25))
        #expect(inserter.paste("second utterance") == .pasted)
        #expect(received == ["first utterance", "second utterance"])

        try await Task.sleep(for: .milliseconds(200))
        #expect(pb.string(forType: .string) == "user original clipboard")
        #expect(pb.data(forType: PasteboardSnapshot.autoGeneratedType) != nil)
        #expect(pb.data(forType: PasteboardSnapshot.transientType) != nil)
    }

    @Test func restoreSkipsWhenClipboardChangedExternally() async throws {
        let pb = freshPasteboard()
        pb.setString("before", forType: .string)
        let inserter = Inserter(
            pasteboard: pb,
            isTrusted: { true },
            hasEditableTarget: { true },
            sendPaste: { _ = pb.string(forType: .string) },
            restoreGraceAfterRead: .milliseconds(80),
            restoreFallbackDelay: .milliseconds(200)
        )

        #expect(inserter.paste("dictated") == .pasted)
        pb.clearContents()
        pb.setString("user copied new thing", forType: .string)

        try await Task.sleep(for: .milliseconds(160))
        #expect(pb.string(forType: .string) == "user copied new thing")
    }

    @Test func snapshotSkipsPromiseTypesAndOversizedPayloads() {
        let pb = freshPasteboard()
        let item = NSPasteboardItem()
        item.setString("keep me", forType: .string)
        item.setData(Data([1, 2, 3]), forType: NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-url"))
        item.setData(Data(repeating: 0xAB, count: 2048), forType: .tiff)
        pb.writeObjects([item])

        let snapshot = PasteboardSnapshot(pb, maxTypeBytes: 1024, maxTotalBytes: 4096)
        pb.clearContents()
        pb.setString("temporary", forType: .string)
        snapshot.restore(to: pb)

        let restored = pb.pasteboardItems?.first
        #expect(restored?.string(forType: .string) == "keep me")
        #expect(restored?.data(forType: NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-url")) == nil)
        #expect(restored?.data(forType: .tiff) == nil)
        #expect(restored?.data(forType: PasteboardSnapshot.autoGeneratedType) != nil)
        #expect(restored?.data(forType: PasteboardSnapshot.transientType) != nil)
    }

    @Test func snapshotPreservesConcealedTypeVerbatimOnRestore() {
        let pb = freshPasteboard()
        let item = NSPasteboardItem()
        item.setString("super-secret-password", forType: .string)
        item.setData(Data(), forType: PasteboardSnapshot.concealedType)
        pb.writeObjects([item])

        let snapshot = PasteboardSnapshot(pb)
        pb.clearContents()
        pb.setString("dictated text", forType: .string)
        snapshot.restore(to: pb)

        let restored = pb.pasteboardItems?.first
        #expect(restored?.string(forType: .string) == "super-secret-password")
        #expect(restored?.data(forType: PasteboardSnapshot.concealedType) == Data())
        #expect(restored?.data(forType: PasteboardSnapshot.autoGeneratedType) != nil)
        #expect(restored?.data(forType: PasteboardSnapshot.transientType) != nil)
    }

    @Test func selectedTextReturnsEmptyImmediatelyWhenRangeLengthIsZeroNeverSendingCopy() async {
        let pb = freshPasteboard()
        pb.setString("keep clipboard", forType: .string)
        var copyCount = 0
        let inserter = Inserter(
            pasteboard: pb,
            isTrusted: { true },
            readSelection: { Inserter.SelectionProbe(rangeLength: 0, text: nil) },
            sendCopy: {
                copyCount += 1
                pb.clearContents()
                pb.setString("entire VS Code line!", forType: .string)
            }
        )

        let selected = await inserter.selectedText()
        #expect(selected.isEmpty)
        #expect(copyCount == 0)
        #expect(pb.string(forType: .string) == "keep clipboard")
    }

    @Test func selectedTextFallsBackToCopyAndRestoresClipboardWhenAXRangeUnavailable() async {
        let pb = freshPasteboard()
        pb.setString("original", forType: .string)
        var copyCount = 0
        let inserter = Inserter(
            pasteboard: pb,
            isTrusted: { true },
            readSelection: { Inserter.SelectionProbe(rangeLength: nil, text: nil) },
            sendCopy: {
                copyCount += 1
                pb.clearContents()
                pb.setString("selected via cmd-c", forType: .string)
            }
        )

        let selected = await inserter.selectedText()
        #expect(selected == "selected via cmd-c")
        #expect(copyCount == 1)
        #expect(pb.string(forType: .string) == "original")
        #expect(pb.data(forType: PasteboardSnapshot.autoGeneratedType) != nil)
        #expect(pb.data(forType: PasteboardSnapshot.transientType) != nil)
    }

    @Test func directAXFastPathBypassesClipboardCompletelyWhenVerifiedAndFallsBackOnSilentNoOp() {
        // 1. Verified native AX insertion: count matches + readback matches.
        var nativeBuffer = "Hello "
        var nativeCaret = 6
        let nativeOK = Inserter.verifyDirectAXInsert(
            text: "SaidDone!",
            beforeRange: CFRange(location: nativeCaret, length: 0),
            beforeCount: nativeBuffer.utf16.count,
            setSelectedText: { inserted in
                nativeBuffer += inserted
                nativeCaret += inserted.utf16.count
                return true
            },
            readCount: { nativeBuffer.utf16.count },
            readRange: { CFRange(location: nativeCaret, length: 0) },
            readSlice: { range in
                let ns = nativeBuffer as NSString
                guard range.location + range.length <= ns.length else { return nil }
                return ns.substring(with: NSRange(location: range.location, length: range.length))
            }
        )
        #expect(nativeOK)
        #expect(nativeBuffer == "Hello SaidDone!")

        // 2. Selection replacement verified via readback even when replaced length equals inserted length.
        var replaceBuffer = "Deploy Verso."
        let replaceOK = Inserter.verifyDirectAXInsert(
            text: "Verc.",
            beforeRange: CFRange(location: 7, length: 5),
            beforeCount: replaceBuffer.utf16.count,
            setSelectedText: { inserted in
                replaceBuffer = "Deploy " + inserted + "."
                return true
            },
            readCount: { replaceBuffer.utf16.count },
            readRange: { CFRange(location: 12, length: 0) },
            readSlice: { range in
                let ns = replaceBuffer as NSString
                return ns.substring(with: NSRange(location: range.location, length: range.length))
            }
        )
        #expect(replaceOK)

        // 3. Silent no-op (Electron/Chromium returns true without modifying text): must return false!
        let silentNoOp = Inserter.verifyDirectAXInsert(
            text: "hello",
            beforeRange: CFRange(location: 0, length: 0),
            beforeCount: 10,
            setSelectedText: { _ in true },
            readCount: { 10 },
            readRange: { CFRange(location: 0, length: 0) },
            readSlice: { _ in "different!" }
        )
        #expect(!silentNoOp)

        // 4. End-to-end Inserter.paste: verified directInsert never touches pasteboard or ConcealedType.
        let pb = freshPasteboard()
        let item = NSPasteboardItem()
        item.setString("top-secret-pw", forType: .string)
        item.setData(Data(), forType: PasteboardSnapshot.concealedType)
        pb.writeObjects([item])
        let initialChangeCount = pb.changeCount

        var directReceived: [String] = []
        var pasteCount = 0
        let directInserter = Inserter(
            pasteboard: pb,
            isTrusted: { true },
            hasEditableTarget: { true },
            directInsert: { text in
                directReceived.append(text)
                return true
            },
            sendPaste: { pasteCount += 1 }
        )
        #expect(directInserter.paste("fast native insert") == .pasted)
        #expect(directReceived == ["fast native insert"])
        #expect(pasteCount == 0)
        #expect(pb.changeCount == initialChangeCount, "direct AX fast-path must never touch the clipboard")
        #expect(pb.pasteboardItems?.first?.data(forType: PasteboardSnapshot.concealedType) == Data())

        // 5. Fallback when directInsert returns false: cleanly pastes via clipboard without double-insert.
        var clipboardReceived = ""
        let fallbackInserter = Inserter(
            pasteboard: pb,
            isTrusted: { true },
            hasEditableTarget: { true },
            directInsert: { _ in false },
            sendPaste: {
                pasteCount += 1
                clipboardReceived = pb.string(forType: .string) ?? ""
            }
        )
        #expect(fallbackInserter.paste("electron fallback") == .pasted)
        #expect(pasteCount == 1)
        #expect(clipboardReceived == "electron fallback")
    }
}

struct CorrectionWatcherTests {
    @Test func midDocumentAnchorExtractsEditedSliceWithoutFullDocumentMatch() {
        let window = "header text before. deploy to Verso now. trailing paragraph after."
        let inserted = "deploy to Verso now."
        let anchor = CorrectionWatcher.makeAnchor(window: window, utf16Start: 100, inserted: inserted)
        #expect(anchor != nil)
        #expect(anchor?.prefix == "header text before. ")
        #expect(anchor?.suffix == " trailing paragraph afte")
        if case let .local(utf16Start: start, utf16Length: length) = anchor?.window {
            #expect(start == 100)
            #expect(length > inserted.utf16.count)
        } else {
            Issue.record("expected .local anchor window, got \(String(describing: anchor?.window))")
        }

        let editedWindow = "header text before. deploy to Vercel now. trailing paragraph after."
        let extracted = CorrectionWatcher.extractEdited(
            window: editedWindow,
            prefix: anchor!.prefix,
            suffix: anchor!.suffix
        )
        #expect(extracted == "deploy to Vercel now.")
        #expect(Lexicon.corrections(inserted: inserted, edited: extracted!) == [Correction(heard: "Verso", meant: "Vercel")])

        let fullAnchor = CorrectionWatcher.makeAnchor(window: window, utf16Start: nil, inserted: inserted)
        #expect(fullAnchor?.window == .fullValue)
        #expect(fullAnchor?.prefix == "header text before. ")
    }
}

@MainActor
struct FirstRunAndPolishTests {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "SaidDonePolishTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func settingsStoreUsesFirstRunDefaultsWhenFileDoesNotExist() throws {
        let cnURL = try temporaryDirectory().appending(path: "settings.json")
        let cnStore = SettingsStore(url: cnURL, languages: ["zh-Hans-CN"], region: "CN")
        #expect(cnStore.prefs.downloadMirror == true)
        #expect(cnStore.prefs.spokenLanguage == .fixed(.chinese))
        #expect(cnStore.prefs.translationTarget == .english)

        let usURL = try temporaryDirectory().appending(path: "settings.json")
        let usStore = SettingsStore(url: usURL, languages: ["en-US"], region: "US")
        #expect(usStore.prefs.downloadMirror == false)
        #expect(usStore.prefs.spokenLanguage == .fixed(.english))
        #expect(usStore.prefs.translationTarget == .chinese)

        usStore.prefs.downloadMirror = true
        let reloaded = SettingsStore(url: usURL, languages: ["en-US"], region: "US")
        #expect(reloaded.prefs.downloadMirror == true)
    }

    @Test func settingsStoreDebouncesTextEditsAndFlushesOnDemand() async throws {
        let url = try temporaryDirectory().appending(path: "settings.json")
        let store = SettingsStore(url: url, languages: ["en-US"], region: "US", debounce: .milliseconds(120))
        store.prefs.personalization.profile = "iOS developer"
        #expect(!FileManager.default.fileExists(atPath: url.path))

        store.flush()
        #expect(FileManager.default.fileExists(atPath: url.path))
        let reloaded = SettingsStore(url: url, languages: ["en-US"], region: "US")
        #expect(reloaded.prefs.personalization.profile == "iOS developer")
    }

    @Test func settingsStoreFlushSkipsRewriteWhenUnmodifiedAndWritesWhenDirty() throws {
        let url = try temporaryDirectory().appending(path: "settings.json")
        let initial = SettingsStore(url: url, languages: ["en-US"], region: "US")
        initial.prefs.sounds = false
        let past = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: url.path)

        let loaded = SettingsStore(url: url, languages: ["en-US"], region: "US", debounce: .milliseconds(200))
        loaded.flush()
        let unchangedMtime = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        #expect(unchangedMtime == past, "flush on an unmodified store must not rewrite settings.json")

        loaded.prefs.personalization.profile = "updated profile"
        loaded.flush()
        let updatedMtime = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        #expect(updatedMtime != nil && updatedMtime! > past)
        #expect(SettingsStore(url: url, languages: ["en-US"], region: "US").prefs.personalization.profile == "updated profile")

        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: url.path)
        loaded.flush()
        let cleanAgainMtime = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        #expect(cleanAgainMtime == past, "subsequent flush after write must be a no-op")
    }

    @Test func dictionaryStoreBacksUpUnreadableJSONBeforeResetting() throws {
        let folder = try temporaryDirectory()
        let url = folder.appending(path: "dictionary.json")
        try Data("{corrupted json".utf8).write(to: url)

        let store = DictionaryStore(url: url)
        #expect(store.lexicon.terms.isEmpty)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(files.contains { $0.hasSuffix(".unreadable.json") })
    }

    @Test func historyStoreOpenPendingAndPersistAudioCreatesPlayableEntry() async throws {
        let store = HistoryStore(folder: try temporaryDirectory())
        let job = HistoryEntry(id: UUID(), created: .now, request: .dictate, app: "com.apple.TextEdit",
                               audioSeconds: 1, hasAudio: false)
        await store.openPending(job)
        let initial = try #require(await store.entry(job.id))
        #expect(initial.outcome == .pending)
        #expect(!initial.hasAudio)

        let samples = AudioSamples(samples: (0..<16_000).map { Float(sin(Double($0) * 0.05) * 0.4) })
        await store.enqueueAudio(samples, for: job.id)
        await store.close(job.id, transcript: "hello", outcome: .delivered("Hello.", .inserted), retention: .forever)
        let updated = try #require(await store.entry(job.id))
        #expect(updated.hasAudio)
        #expect(updated.outcome == .delivered("Hello.", .inserted))
        #expect(FileManager.default.fileExists(atPath: store.audioURL(job.id).path))

        let combined = HistoryEntry(id: UUID(), created: .now, request: .dictate, app: "com.apple.TextEdit",
                                    audioSeconds: 1, hasAudio: false)
        await store.openPendingWithAudio(combined, audio: samples)
        await store.close(combined.id, transcript: "world", outcome: .delivered("World.", .inserted), retention: .forever)
        let closedCombined = try #require(await store.entry(combined.id))
        #expect(closedCombined.hasAudio)
        #expect(closedCombined.outcome == .delivered("World.", .inserted))
    }

    @Test func answerPanelViewParsesHeadingsListsQuotesAndCodeBlocks() {
        let markdown = """
        ### Summary
        Intro line.
        - First item
          - Nested item
        1. Step one
        > Quoted note
        ```swift
        let x = 1
        ```
        """
        let blocks = AnswerPanelView.parseBlocks(markdown)
        #expect(blocks == [
            .heading(level: 3, text: "Summary"),
            .paragraph("Intro line."),
            .bullet(indent: 0, text: "First item"),
            .bullet(indent: 1, text: "Nested item"),
            .numbered(indent: 0, marker: "1.", text: "Step one"),
            .quote("Quoted note"),
            .codeBlock(language: "swift", code: "let x = 1"),
        ])
    }

    @Test func answerPanelCopySetsCopiedConfirmationAndClearsOnClose() {
        let pb = NSPasteboard(name: .init("AnswerPanelCopy-\(UUID().uuidString)"))
        let panel = AnswerPanel(inserter: Inserter(pasteboard: pb, isTrusted: { false }))
        panel.show(question: "q", answer: "hello")
        #expect(!panel.copied)
        panel.copy()
        #expect(panel.copied)
        #expect(pb.string(forType: .string) == "hello")
        panel.close()
        #expect(!panel.copied)
    }
}

@MainActor
struct RecorderStateTests {
    private final class MockBackend: RecorderBackend, @unchecked Sendable {
        struct StartCall: Sendable {
            let generation: Int
            let keep: Bool
            let onCaptureLost: @Sendable (Int) -> Void
            let continuation: CheckedContinuation<BackendStartOutcome, Never>
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        private struct State {
            var cancelledUpTo = 0
            var pendingStarts: [StartCall] = []
            var stoppedGenerations: [Int] = []
            var autoComplete: BackendStartOutcome?
        }

        init(autoComplete: BackendStartOutcome? = nil) {
            state.withLock { $0.autoComplete = autoComplete }
        }

        func cancelUpTo(_ generation: Int) {
            state.withLock { $0.cancelledUpTo = max($0.cancelledUpTo, generation) }
        }

        func start(generation: Int, device: String?, bluetooth: Bool, keep: Bool, capture: Capture,
                   onCaptureLost: @escaping @Sendable (Int) -> Void) async -> BackendStartOutcome {
            if let auto = state.withLock({ $0.autoComplete }) {
                return auto
            }
            return await withCheckedContinuation { continuation in
                state.withLock {
                    $0.pendingStarts.append(StartCall(generation: generation, keep: keep,
                                                      onCaptureLost: onCaptureLost, continuation: continuation))
                }
            }
        }

        func stop(generation: Int) {
            state.withLock {
                $0.cancelledUpTo = max($0.cancelledUpTo, generation)
                $0.stoppedGenerations.append(generation)
            }
        }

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

    @Test func recordingAndMeteringStateMachineTransitions() async throws {
        let backend = MockBackend(autoComplete: .started)
        let recorder = Recorder(backend: backend, isAuthorized: { true }, observeDevices: false)
        #expect(recorder.state == .idle)

        try await recorder.start(.automatic)
        #expect(recorder.state == .recording)
        #expect(recorder.isRecording)
        #expect(!recorder.isMetering)

        _ = recorder.stop()
        #expect(recorder.state == .idle)

        recorder.startMeter(.automatic)
        for _ in 0..<40 where recorder.state != .metering {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(recorder.state == .metering)
        #expect(recorder.isMetering)

        recorder.stopMeter()
        #expect(recorder.state == .idle)
    }

    @Test func startMeterCannotPreemptRecordingWhileStarting() async throws {
        let backend = MockBackend()
        let recorder = Recorder(backend: backend, isAuthorized: { true }, observeDevices: false)

        let recordingTask = Task { try await recorder.start(.automatic) }
        for _ in 0..<20 where backend.pendingCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(recorder.state == .starting(.recording))
        #expect(backend.pendingCount == 1)

        recorder.startMeter(.automatic)
        try await Task.sleep(for: .milliseconds(25))
        #expect(backend.pendingCount == 1, "startMeter must not start a second open or cancel an in-flight recording")
        #expect(recorder.state == .starting(.recording))

        let call = backend.resolveNext(with: .started)
        _ = try await recordingTask.value
        #expect(recorder.state == .recording)

        var lostCount = 0
        recorder.onCaptureLost = { lostCount += 1 }
        call?.onCaptureLost(call?.generation ?? 0)
        try await Task.sleep(for: .milliseconds(25))
        #expect(lostCount == 1)
        #expect(recorder.state == .idle)
    }

    @Test func discardDuringStartingNeverResurrectsRecording() async throws {
        let backend = MockBackend()
        let recorder = Recorder(backend: backend, isAuthorized: { true }, observeDevices: false)

        let recordingTask = Task { try await recorder.start(.automatic) }
        for _ in 0..<20 where backend.pendingCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(recorder.state == .starting(.recording))

        recorder.discard()
        #expect(recorder.state == .idle)

        backend.resolveNext(with: .started)
        _ = try await recordingTask.value
        #expect(recorder.state == .idle)
        #expect(!recorder.isRecording)
    }

    @Test func failedStartReturnsToIdleAndThrowsCaptureError() async {
        let backend = MockBackend(autoComplete: .failed(.noInputDevice))
        let recorder = Recorder(backend: backend, isAuthorized: { true }, observeDevices: false)

        await #expect(throws: CaptureError.noInputDevice) {
            try await recorder.start(.automatic)
        }
        #expect(recorder.state == .idle)
    }

    @Test func captureMuteSuppressesAccumulatedSamples() throws {
        let levels = OSAllocatedUnfairLock(initialState: [Float]())
        let capture = Capture(keep: true) { level in
            levels.withLock { $0.append(level) }
        }
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
        buffer.frameLength = 1024
        if let ptr = buffer.floatChannelData?[0] {
            for i in 0..<1024 { ptr[i] = 0.5 }
        }

        capture.setMuted(true)
        capture.append(buffer)
        #expect(capture.take().isEmpty)
        #expect(levels.withLock { $0.last } == 0)

        capture.setMuted(false)
        capture.append(buffer)
        #expect(!capture.take().isEmpty)
        #expect((levels.withLock { $0.last } ?? 0) > 0)
    }
}
