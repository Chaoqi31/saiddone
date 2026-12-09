import ApplicationServices
import Foundation
import SaidDoneCore

protocol AXContextReader {
    associatedtype Node
    var isTrusted: Bool { get }
    func focusedElement() -> Node?
    func focusedWindow() -> Node?
    func browserURL() -> String?
    func role(of node: Node) -> String?
    func subrole(of node: Node) -> String?
    func selectedRange(of node: Node) -> CFRange?
    func numberOfCharacters(of node: Node) -> Int?
    func string(of node: Node, for range: CFRange) -> String?
    func value(of node: Node) -> String?
    func window(of node: Node) -> Node?
    func title(of node: Node) -> String?
    func children(of node: Node) -> [Node]
    func isSameNode(_ lhs: Node, _ rhs: Node) -> Bool
}

struct LiveAXContextReader: AXContextReader {
    let bundleID: String?
    let pid: pid_t?

    var isTrusted: Bool { AXIsProcessTrusted() }

    func focusedElement() -> AXUIElement? {
        Inserter.focusedElementEnablingManualAXIfNeeded(pid: pid)
    }

    func focusedWindow() -> AXUIElement? {
        guard let pid else { return nil }
        return Inserter.elementAttribute(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute as String)
    }

    func browserURL() -> String? {
        guard BrowserSite.isSupportedBrowser(bundleID) else { return nil }
        return BrowserSite.urlOffMain(frontmost: bundleID, pid: pid)
    }

    func role(of node: AXUIElement) -> String? { Inserter.string(node, kAXRoleAttribute as String) }
    func subrole(of node: AXUIElement) -> String? { Inserter.string(node, kAXSubroleAttribute as String) }
    func selectedRange(of node: AXUIElement) -> CFRange? { Inserter.selectedTextRange(node) }
    func numberOfCharacters(of node: AXUIElement) -> Int? { Inserter.int(node, kAXNumberOfCharactersAttribute as String) }
    func string(of node: AXUIElement, for range: CFRange) -> String? { Inserter.string(node, forRange: range) }
    func value(of node: AXUIElement) -> String? { Inserter.string(node, kAXValueAttribute as String) }
    func window(of node: AXUIElement) -> AXUIElement? { Inserter.elementAttribute(node, kAXWindowAttribute as String) }
    func title(of node: AXUIElement) -> String? { Inserter.string(node, kAXTitleAttribute as String) }
    func isSameNode(_ lhs: AXUIElement, _ rhs: AXUIElement) -> Bool { CFEqual(lhs, rhs) }

    func children(of node: AXUIElement) -> [AXUIElement] {
        guard let raw = Inserter.rawAttribute(node, kAXChildrenAttribute as String) as? [AnyObject] else {
            return []
        }
        let slice = raw.suffix(ContextProbe.windowWalkMaxNodes)
        var result: [AXUIElement] = []
        result.reserveCapacity(slice.count)
        for item in slice where CFGetTypeID(item) == AXUIElementGetTypeID() {
            result.append(item as! AXUIElement)
        }
        return result
    }
}

enum ContextProbe {
    static let beforeCaretLimit = ContextSanitizer.maxBeforeCaretLength
    static let afterCaretLimit = ContextSanitizer.maxAfterCaretLength
    static let fallbackFullValueLimit = 4_000
    static let windowWalkMaxNodes = 40
    static let windowWalkBudget: Duration = .milliseconds(20)
    static let visibleTextLimit = ContextSanitizer.maxVisibleTextLength

    private nonisolated static let skippedContainerRoles: Set<String> = [
        "AXMenuBar", "AXMenu", "AXScrollBar",
    ]

    nonisolated static func captureOffMain(
        appName: String?,
        bundleID: String?,
        pid: pid_t?,
        mode: ScreenContextMode
    ) -> ActiveContext {
        capture(
            appName: appName,
            bundleID: bundleID,
            mode: mode,
            reader: LiveAXContextReader(bundleID: bundleID, pid: pid)
        )
    }

    nonisolated static func capture<R: AXContextReader>(
        appName: String?,
        bundleID: String?,
        mode: ScreenContextMode,
        reader: R,
        maxNodes: Int = windowWalkMaxNodes,
        budget: Duration = windowWalkBudget,
        now: () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) -> ActiveContext {
        guard mode != .off,
              reader.isTrusted,
              !ContextSanitizer.isBlocked(bundleID: bundleID, role: nil, subrole: nil)
        else { return .empty }

        let focused = reader.focusedElement()
        var textBefore: String?
        var textAfter: String?

        if let focused {
            let focusedRole = reader.role(of: focused)
            let focusedSubrole = reader.subrole(of: focused)
            if ContextSanitizer.isBlocked(bundleID: bundleID, role: focusedRole, subrole: focusedSubrole) {
                return .empty
            }

            let docLen = reader.numberOfCharacters(of: focused)
            if let range = reader.selectedRange(of: focused), range.location >= 0, range.length >= 0 {
                let loc = range.location
                let selLen = range.length
                let beforeStart = max(0, loc - beforeCaretLimit)
                let beforeLen = loc - beforeStart
                if beforeLen > 0 {
                    textBefore = reader.string(of: focused, for: CFRange(location: beforeStart, length: beforeLen))
                }

                var afterStart = loc + selLen
                var afterLen = 0
                if let docLen {
                    afterStart = min(docLen, afterStart)
                    let afterEnd = min(docLen, afterStart + afterCaretLimit)
                    afterLen = max(0, afterEnd - afterStart)
                    if afterLen > 0 {
                        textAfter = reader.string(of: focused, for: CFRange(location: afterStart, length: afterLen))
                    }
                }

                let needBefore = beforeLen > 0 && textBefore == nil
                let needAfter = afterLen > 0 && textAfter == nil
                if (needBefore || needAfter), let docLen, docLen <= fallbackFullValueLimit,
                   let full = reader.value(of: focused) {
                    if needBefore {
                        textBefore = utf16Slice(full, start: beforeStart, end: loc)
                    }
                    if needAfter {
                        textAfter = utf16Slice(full, start: afterStart, end: afterStart + afterLen)
                    }
                }
            } else if let docLen, docLen > 0, docLen <= fallbackFullValueLimit,
                      focusedRole != "AXWindow", focusedRole != "AXApplication" {
                textBefore = reader.value(of: focused)
            }
        }

        let activeWindow = focused.flatMap(reader.window(of:)) ?? reader.focusedWindow()
        let windowTitle = activeWindow.flatMap(reader.title(of:))
        let siteURL = reader.browserURL()

        var visibleText: String?
        if mode == .window, let activeWindow {
            visibleText = collectVisibleText(
                in: activeWindow,
                excluding: focused,
                reader: reader,
                maxNodes: maxNodes,
                budget: budget,
                now: now
            )
        }

        return ContextSanitizer.sanitize(
            appName: appName,
            bundleID: bundleID,
            windowTitle: windowTitle,
            siteDomain: siteURL,
            textBeforeCaret: textBefore,
            textAfterCaret: textAfter,
            visibleText: visibleText,
            isSecureField: false
        )
    }

    private nonisolated static func collectVisibleText<R: AXContextReader>(
        in root: R.Node,
        excluding focused: R.Node?,
        reader: R,
        maxNodes: Int,
        budget: Duration,
        now: () -> ContinuousClock.Instant
    ) -> String? {
        guard maxNodes > 0 else { return nil }
        let deadline = now().advanced(by: budget)
        var queue = Array(reader.children(of: root).suffix(maxNodes))
        var index = 0
        var visited = 0
        var snippets: [String] = []

        while index < queue.count, visited < maxNodes, now() < deadline {
            let node = queue[index]
            index += 1
            visited += 1

            if let focused, reader.isSameNode(node, focused) { continue }
            let nodeRole = reader.role(of: node)
            let nodeSubrole = reader.subrole(of: node)
            if ContextSanitizer.isBlocked(bundleID: nil, role: nodeRole, subrole: nodeSubrole) { continue }
            if let nodeRole, skippedContainerRoles.contains(nodeRole) { continue }

            if nodeRole == "AXStaticText" || nodeRole == "AXTextArea" {
                let raw: String?
                if nodeRole == "AXTextArea", let count = reader.numberOfCharacters(of: node), count > fallbackFullValueLimit {
                    let start = max(0, count - visibleTextLimit)
                    raw = reader.string(of: node, for: CFRange(location: start, length: count - start))
                } else {
                    let value = reader.value(of: node)
                    if let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        raw = value
                    } else if nodeRole == "AXStaticText" {
                        raw = reader.title(of: node)
                    } else {
                        raw = nil
                    }
                }
                if let raw {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        snippets.append(trimmed.count > visibleTextLimit ? String(trimmed.suffix(visibleTextLimit)) : trimmed)
                    }
                }
            } else if visited < maxNodes {
                let remaining = maxNodes - visited
                let kids = reader.children(of: node)
                if !kids.isEmpty {
                    queue.append(contentsOf: kids.suffix(remaining))
                }
            }
        }

        guard !snippets.isEmpty else { return nil }
        return snippets.joined(separator: "\n")
    }

    private nonisolated static func utf16Slice(_ string: String, start: Int, end: Int) -> String? {
        let ns = string as NSString
        let length = ns.length
        var lo = max(0, min(start, length))
        var hi = max(lo, min(end, length))
        guard hi > lo else { return nil }
        while lo < hi, Range(NSRange(location: lo, length: hi - lo), in: string) == nil {
            if lo + 1 <= hi, Range(NSRange(location: lo + 1, length: hi - (lo + 1)), in: string) != nil {
                lo += 1
                break
            }
            if hi - 1 >= lo, Range(NSRange(location: lo, length: (hi - 1) - lo), in: string) != nil {
                hi -= 1
                break
            }
            lo += 1
            if hi > lo { hi -= 1 }
        }
        guard hi > lo, let range = Range(NSRange(location: lo, length: hi - lo), in: string) else { return nil }
        return String(string[range])
    }
}
