import AppKit
import AVFoundation
import Foundation
import os
import SaidDoneCore
import SaidDoneEngines
import Testing
@testable import SaidDoneApp

struct ContextProbeTests {
    private final class MockAXNode {
        let id: String
        var role: String?
        var subrole: String?
        var title: String?
        var value: String?
        var selectedRange: CFRange?
        var numberOfCharacters: Int?
        var supportsForRange: Bool
        weak var window: MockAXNode?
        var children: [MockAXNode]

        init(
            id: String = UUID().uuidString,
            role: String? = nil,
            subrole: String? = nil,
            title: String? = nil,
            value: String? = nil,
            selectedRange: CFRange? = nil,
            numberOfCharacters: Int? = nil,
            supportsForRange: Bool = true,
            window: MockAXNode? = nil,
            children: [MockAXNode] = []
        ) {
            self.id = id
            self.role = role
            self.subrole = subrole
            self.title = title
            self.value = value
            self.selectedRange = selectedRange
            self.numberOfCharacters = numberOfCharacters
            self.supportsForRange = supportsForRange
            self.window = window
            self.children = children
        }
    }

    private func runCapture(
        appName: String? = "Cursor",
        bundleID: String? = "com.todesktop.cursor",
        mode: ScreenContextMode = .cursor,
        maxNodes: Int = ContextProbe.windowWalkMaxNodes,
        budget: Duration = ContextProbe.windowWalkBudget,
        now: () -> ContinuousClock.Instant = { ContinuousClock.now },
        isTrusted: Bool = true,
        focused: MockAXNode?,
        focusedWindow: MockAXNode? = nil,
        browserURL: String? = nil,
        onFocused: (() -> Void)? = nil,
        onBrowserURL: (() -> Void)? = nil,
        onValueRead: ((MockAXNode) -> Void)? = nil,
        onRangeRead: ((MockAXNode, CFRange) -> Void)? = nil,
        onRoleRead: ((MockAXNode) -> Void)? = nil
    ) -> ActiveContext {
        ContextProbe.capture(
            appName: appName,
            bundleID: bundleID,
            mode: mode,
            maxNodes: maxNodes,
            budget: budget,
            now: now,
            isTrusted: { isTrusted },
            focusedElement: {
                onFocused?()
                return focused
            },
            focusedWindow: { focusedWindow },
            browserURL: {
                onBrowserURL?()
                return browserURL
            },
            role: {
                onRoleRead?($0)
                return $0.role
            },
            subrole: { $0.subrole },
            selectedRange: { $0.selectedRange },
            numberOfCharacters: { $0.numberOfCharacters ?? $0.value?.utf16.count },
            stringForRange: { node, range in
                onRangeRead?(node, range)
                guard node.supportsForRange, let text = node.value else { return nil }
                let ns = text as NSString
                guard range.location >= 0, range.length >= 0, range.location + range.length <= ns.length else { return nil }
                return ns.substring(with: NSRange(location: range.location, length: range.length))
            },
            valueString: { node in
                onValueRead?(node)
                return node.value
            },
            window: { $0.window },
            title: { $0.title },
            children: { $0.children },
            isSameNode: { $0 === $1 }
        )
    }

    @Test func offUntrustedAndBlockedBundleShortCircuitWithoutTouchingAX() {
        let node = MockAXNode(role: "AXTextArea", value: "hello", selectedRange: CFRange(location: 5, length: 0))
        var focusedCalls = 0
        var urlCalls = 0

        #expect(runCapture(mode: .off, focused: node, onFocused: { focusedCalls += 1 }, onBrowserURL: { urlCalls += 1 }) == .empty)
        #expect(runCapture(isTrusted: false, focused: node, onFocused: { focusedCalls += 1 }, onBrowserURL: { urlCalls += 1 }) == .empty)
        #expect(runCapture(bundleID: "com.1password.1password", focused: node, onFocused: { focusedCalls += 1 }, onBrowserURL: { urlCalls += 1 }) == .empty)
        #expect(runCapture(bundleID: "com.apple.Passwords", focused: node, onFocused: { focusedCalls += 1 }, onBrowserURL: { urlCalls += 1 }) == .empty)
        #expect(focusedCalls == 0)
        #expect(urlCalls == 0)
    }

    @Test func secureFocusedFieldImmediatelyReturnsEmptyWithoutReadingTextOrURL() {
        let window = MockAXNode(role: "AXWindow", title: "Login")
        let byRole = MockAXNode(role: "AXSecureTextField", value: "hunter2", selectedRange: CFRange(location: 7, length: 0), window: window)
        let bySubrole = MockAXNode(role: "AXTextField", subrole: "AXSecureTextField", value: "hunter2", selectedRange: CFRange(location: 7, length: 0), window: window)

        var valueReads = 0
        var rangeReads = 0
        var urlReads = 0
        for secureNode in [byRole, bySubrole] {
            let result = runCapture(
                bundleID: "com.google.Chrome",
                mode: .window,
                focused: secureNode,
                browserURL: "https://github.com/login",
                onBrowserURL: { urlReads += 1 },
                onValueRead: { _ in valueReads += 1 },
                onRangeRead: { _, _ in rangeReads += 1 }
            )
            #expect(result == .empty)
        }
        #expect(valueReads == 0)
        #expect(rangeReads == 0)
        #expect(urlReads == 0)
    }

    @Test func boundedCaretSlicingUsesForRangeOnHugeDocsAndFallsBackOnlyUnder4000Chars() {
        // 1. Huge 10,000-char doc with forRange supported: reads exact bounded slices and NEVER calls AXValue.
        let prefix = String(repeating: "x", count: 5_000) + "We need ContextProbe "
        let selection = "REPLACE_ME"
        let suffix = " right away." + String(repeating: "y", count: 5_000)
        let hugeText = prefix + selection + suffix
        let caretLoc = prefix.utf16.count
        let selLen = selection.utf16.count
        let hugeWindow = MockAXNode(role: "AXWindow", title: "ContextProbe.swift — SaidDone")
        let hugeEditor = MockAXNode(
            role: "AXTextArea",
            value: hugeText,
            selectedRange: CFRange(location: caretLoc, length: selLen),
            numberOfCharacters: hugeText.utf16.count,
            supportsForRange: true,
            window: hugeWindow
        )

        var hugeValueReads = 0
        var requestedRanges: [NSRange] = []
        let hugeCtx = runCapture(
            mode: .cursor,
            focused: hugeEditor,
            onValueRead: { _ in hugeValueReads += 1 },
            onRangeRead: { _, range in requestedRanges.append(NSRange(location: range.location, length: range.length)) }
        )
        #expect(hugeValueReads == 0)
        #expect(requestedRanges == [
            NSRange(location: caretLoc - 300, length: 300),
            NSRange(location: caretLoc + selLen, length: 100),
        ])
        #expect(hugeCtx.textBeforeCaret?.hasSuffix("We need ContextProbe ") == true)
        #expect(hugeCtx.textAfterCaret?.hasPrefix(" right away.") == true)
        #expect(hugeCtx.windowTitle == "ContextProbe.swift — SaidDone")
        #expect(hugeCtx.entities.contains("ContextProbe"))

        // 2. Small doc (<= 4_000 chars) where forRange returns nil: falls back to AXValue once and slices safely.
        let smallText = "Ship 😀 WhisperKit now."
        let smallCaret = ("Ship 😀 " as NSString).length
        let smallField = MockAXNode(
            role: "AXTextField",
            value: smallText,
            selectedRange: CFRange(location: smallCaret, length: 0),
            numberOfCharacters: smallText.utf16.count,
            supportsForRange: false
        )
        var smallValueReads = 0
        let smallCtx = runCapture(
            mode: .cursor,
            focused: smallField,
            onValueRead: { _ in smallValueReads += 1 }
        )
        #expect(smallValueReads == 1)
        #expect(smallCtx.textBeforeCaret == "Ship 😀 ")
        #expect(smallCtx.textAfterCaret == "WhisperKit now.")

        // 3. Huge doc (> 4_000 chars) where forRange returns nil: must NOT fall back to AXValue!
        let unsupportedHuge = MockAXNode(
            role: "AXTextArea",
            value: hugeText,
            selectedRange: CFRange(location: caretLoc, length: 0),
            numberOfCharacters: hugeText.utf16.count,
            supportsForRange: false
        )
        var blockedHugeValueReads = 0
        let blockedHugeCtx = runCapture(
            mode: .cursor,
            focused: unsupportedHuge,
            onValueRead: { _ in blockedHugeValueReads += 1 }
        )
        #expect(blockedHugeValueReads == 0)
        #expect(blockedHugeCtx.textBeforeCaret == nil)
        #expect(blockedHugeCtx.textAfterCaret == nil)
    }

    @Test func cursorModeSkipsWindowTraversalAndExtractsBareBrowserDomain() {
        let message = MockAXNode(role: "AXStaticText", value: "Should not be visited in cursor mode")
        let window = MockAXNode(role: "AXWindow", title: "PR #42 · SaidDone", children: [message])
        let input = MockAXNode(
            role: "AXTextArea",
            value: "LGTM on WhisperKit ",
            selectedRange: CFRange(location: 19, length: 0),
            window: window
        )
        window.children.append(input)

        var visitedMessage = false
        let ctx = runCapture(
            appName: "Google Chrome",
            bundleID: "com.google.Chrome",
            mode: .cursor,
            focused: input,
            browserURL: "https://github.com/Chaoqi31/SaidDone/pull/42?tab=files",
            onRoleRead: { if $0 === message { visitedMessage = true } }
        )
        #expect(!visitedMessage)
        #expect(ctx.siteDomain == "github.com")
        #expect(ctx.windowTitle == "PR #42 · SaidDone")
        #expect(ctx.textBeforeCaret == "LGTM on WhisperKit ")
        #expect(ctx.visibleText == nil)
    }

    @Test func windowModeCapsWalkAt40NodesSkipsFocusedAndSecureChildren() {
        let focusedInput = MockAXNode(
            role: "AXTextArea",
            value: "FOCUSED_DRAFT_ONLY",
            selectedRange: CFRange(location: 18, length: 0)
        )
        let secureChild = MockAXNode(
            role: "AXTextField",
            subrole: "AXSecureTextField",
            value: "TOP_SECRET_PASSWORD_CHILD"
        )
        let staticLabels = (1...60).map { i in
            MockAXNode(id: "msg-\(i)", role: "AXStaticText", value: "Message_\(i)")
        }
        // Place focused and secure nodes near the tail so the bounded walk actually encounters and skips them.
        let container = MockAXNode(role: "AXGroup", children: staticLabels.dropLast(2) + [focusedInput, secureChild] + staticLabels.suffix(2))
        let window = MockAXNode(role: "AXWindow", title: "Team Chat", children: [container])
        focusedInput.window = window

        var visitedNodes = 0
        let ctx = runCapture(
            appName: "Slack",
            bundleID: "com.tinyspeck.slackmacgap",
            mode: .window,
            maxNodes: 40,
            focused: focusedInput,
            onRoleRead: { node in
                if node !== focusedInput { visitedNodes += 1 }
            }
        )

        // Visited count is strictly capped by maxNodes = 40 (never walks all 62 children).
        #expect(visitedNodes <= 40)
        // Focused draft stays in before_cursor and is NOT duplicated into visible_window.
        #expect(ctx.textBeforeCaret == "FOCUSED_DRAFT_ONLY")
        #expect(ctx.visibleText?.contains("FOCUSED_DRAFT_ONLY") == false)
        // Secure child text is strictly skipped.
        #expect(ctx.visibleText?.contains("TOP_SECRET_PASSWORD_CHILD") == false)
        // Recent messages from the tail of the list are captured.
        #expect(ctx.visibleText?.contains("Message_60") == true)
    }

    @Test func windowModeStopsWhenTimeBudgetExpires() {
        let nodes = (1...10).map { MockAXNode(role: "AXStaticText", value: "Line \($0)") }
        let window = MockAXNode(role: "AXWindow", title: "Slow App", children: nodes)
        let focused = MockAXNode(role: "AXTextArea", value: "hi", selectedRange: CFRange(location: 2, length: 0), window: window)

        let base = ContinuousClock.now
        var tick = 0
        let ctx = runCapture(
            mode: .window,
            budget: .milliseconds(20),
            now: {
                defer { tick += 1 }
                // First call sets deadline = base + 20ms; third call jumps past deadline after 1 node.
                return tick <= 1 ? base : base.advanced(by: .milliseconds(25))
            },
            focused: focused
        )
        #expect(ctx.visibleText == "Line 1")
    }
}

@MainActor
struct DictationContextWiringTests {
    private final class ControllableBackend: RecorderBackend, @unchecked Sendable {
        struct StartCall: Sendable {
            let generation: Int
            let capture: Capture
            let continuation: CheckedContinuation<BackendStartOutcome, Never>
        }

        private let state = OSAllocatedUnfairLock(initialState: [StartCall]())

        func cancelUpTo(_ generation: Int) {}
        func stop(generation: Int) {}

        func start(generation: Int, device: String?, bluetooth: Bool, keep: Bool, capture: Capture,
                   onCaptureLost: @escaping @Sendable (Int) -> Void) async -> BackendStartOutcome {
            await withCheckedContinuation { continuation in
                state.withLock {
                    $0.append(StartCall(generation: generation, capture: capture, continuation: continuation))
                }
            }
        }

        var pendingCount: Int { state.withLock(\.count) }

        @discardableResult
        func resolveNext(with outcome: BackendStartOutcome) -> StartCall? {
            let call = state.withLock { calls -> StartCall? in
                guard !calls.isEmpty else { return nil }
                return calls.removeFirst()
            }
            call?.continuation.resume(returning: outcome)
            return call
        }
    }

    private struct ProbeRecord: Sendable {
        var calls: [ScreenContextMode] = []
        var cancelledCount = 0
    }

    private func makeHarness(
        mode: ScreenContextMode,
        shareWithCloud: Bool,
        localAI: Bool = false,
        inserter: Inserter? = nil,
        probe: @escaping Dictation.ContextCapture
    ) throws -> (dictation: Dictation, backend: ControllableBackend, recorder: Recorder) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "SaidDoneContextTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let files = ModelFiles(root: folder)
        let whisperFolder = files.folder(.whisper(.largeV3TurboCompact))
        try FileManager.default.createDirectory(at: whisperFolder, withIntermediateDirectories: true)
        try Data().write(to: whisperFolder.appending(path: ".saiddone-complete"))
        if localAI {
            let qwenFolder = files.folder(.qwen(.qwen3_4B))
            try FileManager.default.createDirectory(at: qwenFolder, withIntermediateDirectories: true)
            try Data().write(to: qwenFolder.appending(path: ".saiddone-complete"))
        }

        let settings = SettingsStore(url: folder.appending(path: "settings.json"))
        settings.prefs.speech = .whisper(.largeV3TurboCompact)
        settings.prefs.ai = localAI
            ? .qwen(.qwen3_4B)
            : .cloud(CloudEndpoint(vendor: "ollama", baseURL: URL(string: "http://127.0.0.1:1/v1")!, model: "test"))
        settings.prefs.screenContext = mode
        settings.prefs.shareContextWithCloud = shareWithCloud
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
            pasteboard: NSPasteboard(name: .init("ContextWiring-\(UUID().uuidString)")),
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
            setup: setup,
            contextProbe: probe
        )
        return (dictation, backend, recorder)
    }

    private func waitUntil(timeoutMs: Int = 1_000, _ condition: () -> Bool) async {
        let steps = max(1, timeoutMs / 5)
        for _ in 0..<steps {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func contextCaptureRespectsOffAndCloudPrivacyToggle() async throws {
        let record = OSAllocatedUnfairLock(initialState: ProbeRecord())
        let probe: Dictation.ContextCapture = { _, _, _, mode in
            record.withLock { $0.calls.append(mode) }
            return ActiveContext(appName: "Cursor")
        }

        // 1. Off: never starts context capture.
        let offHarness = try makeHarness(mode: .off, shareWithCloud: true, probe: probe)
        offHarness.dictation.start(.dictation)
        await waitUntil { offHarness.backend.pendingCount == 1 }
        offHarness.dictation.cancel()
        #expect(record.withLock(\.calls).isEmpty)

        // 2. Cloud AI with shareContextWithCloud = false: never starts context capture.
        let privateCloud = try makeHarness(mode: .cursor, shareWithCloud: false, localAI: false, probe: probe)
        privateCloud.dictation.start(.dictation)
        await waitUntil { privateCloud.backend.pendingCount == 1 }
        privateCloud.dictation.cancel()
        #expect(record.withLock(\.calls).isEmpty)

        // 3. Local AI with shareContextWithCloud = false: still captures context on-device.
        let localHarness = try makeHarness(mode: .window, shareWithCloud: false, localAI: true, probe: probe)
        if localHarness.dictation.phase == .idle {
            localHarness.dictation.start(.dictation)
            // On builds without Metal shaders, local AI is blocked at setup.recordingBlocker; only assert when allowed.
            if localHarness.dictation.notice == nil {
                await waitUntil { !record.withLock(\.calls).isEmpty }
                #expect(record.withLock(\.calls) == [.window])
                localHarness.dictation.cancel()
            }
        }
    }

    @Test func discardAndSilenceDropCancelInFlightContextTask() async throws {
        let record = OSAllocatedUnfairLock(initialState: ProbeRecord())
        let slowProbe: Dictation.ContextCapture = { _, _, _, mode in
            record.withLock { $0.calls.append(mode) }
            do {
                try await Task.sleep(for: .seconds(10))
            } catch {
                record.withLock { $0.cancelledCount += 1 }
            }
            return .empty
        }

        // 1. Discard recording cancels context task.
        let harness = try makeHarness(mode: .cursor, shareWithCloud: true, probe: slowProbe)
        harness.dictation.start(.dictation)
        await waitUntil { record.withLock(\.calls).count == 1 }
        harness.dictation.cancel()
        await waitUntil { record.withLock(\.cancelledCount) == 1 }
        #expect(record.withLock(\.cancelledCount) == 1)

        // 2. Ending a silent recording drops the job and cancels the context task.
        harness.dictation.start(.dictation)
        await waitUntil { record.withLock(\.calls).count == 2 && harness.backend.pendingCount == 1 }
        harness.backend.resolveNext(with: .started)
        await waitUntil { harness.recorder.state == .recording }
        harness.dictation.finish()
        await waitUntil { record.withLock(\.cancelledCount) == 2 }
        #expect(record.withLock(\.cancelledCount) == 2)
        #expect(harness.dictation.notice == .nothingHeard)
    }

    @Test func cancellingAskJobDuringSelectionWaitCancelsContextTask() async throws {
        let record = OSAllocatedUnfairLock(initialState: ProbeRecord())
        let slowProbe: Dictation.ContextCapture = { _, _, _, mode in
            record.withLock { $0.calls.append(mode) }
            do {
                try await Task.sleep(for: .seconds(10))
            } catch {
                record.withLock { $0.cancelledCount += 1 }
            }
            return .empty
        }

        let pb = NSPasteboard(name: .init("ContextCancelAsk-\(UUID().uuidString)"))
        pb.clearContents()
        let inserter = Inserter(
            pasteboard: pb,
            isTrusted: { true },
            readSelection: { Inserter.SelectionProbe(rangeLength: nil, text: nil) },
            sendCopy: {}
        )
        let harness = try makeHarness(mode: .cursor, shareWithCloud: true, inserter: inserter, probe: slowProbe)
        harness.dictation.start(.ask)
        await waitUntil { harness.backend.pendingCount == 1 && record.withLock(\.calls).count == 1 }
        let startCall = try #require(harness.backend.resolveNext(with: .started))
        await waitUntil { harness.recorder.state == .recording }

        // Append audible speech so end() enters Ask selection wait rather than dropping on silence.
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
        buffer.frameLength = 16_000
        if let ptr = buffer.floatChannelData?[0] {
            for i in 0..<16_000 { ptr[i] = Float(sin(Double(i) * 0.05) * 0.4) }
        }
        startCall.capture.append(buffer)

        harness.dictation.finish()
        harness.dictation.cancel()
        await waitUntil { record.withLock(\.cancelledCount) == 1 && !harness.dictation.isBusy }
        #expect(record.withLock(\.cancelledCount) == 1)
    }
}
