import ApplicationServices
import Foundation
import SaidDoneCore

/// Watches the field SaidDone just pasted into for 20 seconds. When the user fixes a word there ("Verso" → "Vercel"),
/// the correction is handed to the dictionary. Prefers a small local character window via
/// `AXStringForRangeParameterizedAttribute` (falling back to `AXValue` when unsupported) and stores only word pairs,
/// never the field's contents.
@MainActor
final class CorrectionWatcher {
    struct Anchor: Equatable {
        /// UTF-16 offset where the local window begins (nil in full-value fallback mode).
        let windowStart: Int?
        /// UTF-16 length to read for the local window.
        let windowLength: Int
        /// Short context immediately before the inserted text inside the window.
        let prefix: String
        /// Short context immediately after the inserted text inside the window (empty at end of field).
        let suffix: String
    }

    private struct Watch {
        let element: AXUIElement
        let inserted: String
        let insertedUTF16Length: Int
        let prePasteLocation: Int?
        let started: Date
        var anchor: Anchor?
        var lastEdited: String?
        var lastChange: Date
    }

    private let onLearned: ([Correction]) -> Void
    private var watch: Watch?
    private var timer: Timer?

    private static let windowDuration: TimeInterval = 20
    private static let settleDuration: TimeInterval = 2
    nonisolated private static let contextMargin = 24
    nonisolated private static let editGrowthMargin = 64
    private static let maxFallbackValueCharacters = 50_000

    init(onLearned: @escaping ([Correction]) -> Void) {
        self.onLearned = onLearned
    }

    /// Call right after pasting `text` into the focused field.
    func watch(inserted text: String) {
        stop()
        guard !text.isEmpty, let element = Inserter.focusedElement() else { return }
        let prePasteLocation = Inserter.selectedTextRange(element)?.location
        watch = Watch(
            element: element,
            inserted: text,
            insertedUTF16Length: (text as NSString).length,
            prePasteLocation: prePasteLocation,
            started: .now,
            lastChange: .now
        )
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        watch = nil
    }

    private func poll() {
        guard var watch else { return stop() }
        let now = Date.now
        guard now.timeIntervalSince(watch.started) <= Self.windowDuration else { return finish() }
        // Stop polling immediately when focus disappears; if focus moved to another element, harvest edits first.
        guard let focused = Inserter.focusedElement() else { return stop() }
        if !CFEqual(focused, watch.element) { return finish() }

        let currentEdited: String?
        if let anchor = watch.anchor {
            guard let slice = readWindow(watch.element, anchor: anchor) else { return stop() }
            currentEdited = Self.extractEdited(window: slice, prefix: anchor.prefix, suffix: anchor.suffix)
        } else {
            guard let anchor = locateAnchor(for: watch) else { return stop() }
            watch.anchor = anchor
            watch.lastEdited = watch.inserted
            watch.lastChange = now
            self.watch = watch
            return
        }

        guard let currentEdited else { return stop() }
        if currentEdited == watch.lastEdited {
            // Once the user pauses after editing, learn right away.
            if now.timeIntervalSince(watch.lastChange) >= Self.settleDuration, currentEdited != watch.inserted {
                finish()
            }
            return
        }
        watch.lastChange = now
        watch.lastEdited = currentEdited
        self.watch = watch
    }

    private func locateAnchor(for watch: Watch) -> Anchor? {
        let docLength = Inserter.int(watch.element, kAXNumberOfCharactersAttribute as String)
        let caret = Inserter.selectedTextRange(watch.element)?.location
        var candidates: [Int] = []
        if let pre = watch.prePasteLocation { candidates.append(pre) }
        if let caret {
            let inferred = max(0, caret - watch.insertedUTF16Length)
            if !candidates.contains(inferred) { candidates.append(inferred) }
        }

        // Fast path: probe a small local window via AXStringForRangeParameterizedAttribute.
        for candidate in candidates {
            let start = max(0, candidate - Self.contextMargin)
            let desiredLength = (candidate - start) + watch.insertedUTF16Length + Self.contextMargin * 2
            let length = docLength.map { max(0, min(desiredLength, $0 - start)) } ?? desiredLength
            guard length >= watch.insertedUTF16Length,
                  let slice = Inserter.string(watch.element, forRange: CFRange(location: start, length: length)),
                  let anchor = Self.makeAnchor(window: slice, windowStart: start, inserted: watch.inserted)
            else { continue }
            return anchor
        }

        // Fallback for controls that do not implement AXStringForRangeParameterizedAttribute.
        if let docLength, docLength > Self.maxFallbackValueCharacters { return nil }
        guard let full = Inserter.string(watch.element, kAXValueAttribute as String) else { return nil }
        return Self.makeAnchor(window: full, windowStart: nil, inserted: watch.inserted)
    }

    private func readWindow(_ element: AXUIElement, anchor: Anchor) -> String? {
        if let start = anchor.windowStart {
            let docLength = Inserter.int(element, kAXNumberOfCharactersAttribute as String)
            let length = docLength.map { max(0, min(anchor.windowLength, $0 - start)) } ?? anchor.windowLength
            guard length > 0 else { return nil }
            return Inserter.string(element, forRange: CFRange(location: start, length: length))
        }
        return Inserter.string(element, kAXValueAttribute as String)
    }

    private func finish() {
        defer { stop() }
        guard let watch, let edited = watch.lastEdited, edited != watch.inserted else { return }
        let corrections = Lexicon.corrections(inserted: watch.inserted, edited: edited)
        if !corrections.isEmpty { onLearned(corrections) }
    }

    /// Builds an anchor from a window containing `inserted` (works at the end or middle of a document).
    nonisolated static func makeAnchor(window: String, windowStart: Int?, inserted: String) -> Anchor? {
        guard let range = window.range(of: inserted, options: .backwards) else { return nil }
        let before = String(window[..<range.lowerBound])
        let after = String(window[range.upperBound...])
        let prefix = windowStart == nil ? before : String(before.suffix(contextMargin))
        let adjustedStart = windowStart.map { $0 + ((before as NSString).length - (prefix as NSString).length) }
        let suffix = String(after.prefix(contextMargin))
        let windowLength = (prefix as NSString).length + (inserted as NSString).length
            + (suffix as NSString).length + editGrowthMargin
        return Anchor(windowStart: adjustedStart, windowLength: windowLength, prefix: prefix, suffix: suffix)
    }

    /// Extracts the user-edited text between `prefix` and `suffix` inside the latest window read.
    nonisolated static func extractEdited(window: String, prefix: String, suffix: String) -> String? {
        let startIndex: String.Index
        if prefix.isEmpty {
            startIndex = window.startIndex
        } else if let range = window.range(of: prefix) {
            startIndex = range.upperBound
        } else {
            return nil
        }
        let tail = window[startIndex...]
        if suffix.isEmpty {
            return String(tail)
        }
        guard let endRange = tail.range(of: suffix) else { return nil }
        return String(tail[..<endRange.lowerBound])
    }
}
