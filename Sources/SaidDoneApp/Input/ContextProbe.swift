import ApplicationServices
import Foundation
import SaidDoneCore

/// Off-main Accessibility reader for surrounding cursor and window context.
/// Requires no Screen Recording permission and enforces password-manager / secure-field blocks at the boundary.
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
            isTrusted: { AXIsProcessTrusted() },
            focusedElement: { Inserter.focusedElementEnablingManualAXIfNeeded(pid: pid) },
            focusedWindow: {
                guard let pid else { return nil }
                let app = AXUIElementCreateApplication(pid)
                return Inserter.elementAttribute(app, kAXFocusedWindowAttribute as String)
            },
            browserURL: {
                guard BrowserSite.isSupportedBrowser(bundleID) else { return nil }
                return BrowserSite.urlOffMain(frontmost: bundleID, pid: pid)
            },
            role: { Inserter.string($0, kAXRoleAttribute as String) },
            subrole: { Inserter.string($0, kAXSubroleAttribute as String) },
            selectedRange: { Inserter.selectedTextRange($0) },
            numberOfCharacters: { Inserter.int($0, kAXNumberOfCharactersAttribute as String) },
            stringForRange: { Inserter.string($0, forRange: $1) },
            valueString: { Inserter.string($0, kAXValueAttribute as String) },
            window: { Inserter.elementAttribute($0, kAXWindowAttribute as String) },
            title: { Inserter.string($0, kAXTitleAttribute as String) },
            children: { Self.children(of: $0) },
            isSameNode: { CFEqual($0, $1) }
        )
    }

    nonisolated static func capture<Node>(
        appName: String?,
        bundleID: String?,
        mode: ScreenContextMode,
        maxNodes: Int = windowWalkMaxNodes,
        budget: Duration = windowWalkBudget,
        now: () -> ContinuousClock.Instant = { ContinuousClock.now },
        isTrusted: () -> Bool,
        focusedElement: () -> Node?,
        focusedWindow: () -> Node? = { nil },
        browserURL: () -> String?,
        role: (Node) -> String?,
        subrole: (Node) -> String?,
        selectedRange: (Node) -> CFRange?,
        numberOfCharacters: (Node) -> Int?,
        stringForRange: (Node, CFRange) -> String?,
        valueString: (Node) -> String?,
        window: (Node) -> Node?,
        title: (Node) -> String?,
        children: (Node) -> [Node],
        isSameNode: (Node, Node) -> Bool
    ) -> ActiveContext {
        guard mode != .off,
              isTrusted(),
              !ContextSanitizer.isBlocked(bundleID: bundleID, role: nil, subrole: nil)
        else { return .empty }

        let focused = focusedElement()
        var textBefore: String?
        var textAfter: String?

        if let focused {
            let focusedRole = role(focused)
            let focusedSubrole = subrole(focused)
            if ContextSanitizer.isBlocked(bundleID: bundleID, role: focusedRole, subrole: focusedSubrole) {
                return .empty
            }

            let docLen = numberOfCharacters(focused)
            if let range = selectedRange(focused), range.location >= 0, range.length >= 0 {
                let loc = range.location
                let selLen = range.length
                let beforeStart = max(0, loc - beforeCaretLimit)
                let beforeLen = loc - beforeStart
                if beforeLen > 0 {
                    textBefore = stringForRange(focused, CFRange(location: beforeStart, length: beforeLen))
                }

                var afterStart = loc + selLen
                var afterLen = 0
                if let docLen {
                    afterStart = min(docLen, afterStart)
                    let afterEnd = min(docLen, afterStart + afterCaretLimit)
                    afterLen = max(0, afterEnd - afterStart)
                    if afterLen > 0 {
                        textAfter = stringForRange(focused, CFRange(location: afterStart, length: afterLen))
                    }
                }

                let needBefore = beforeLen > 0 && textBefore == nil
                let needAfter = afterLen > 0 && textAfter == nil
                if (needBefore || needAfter), let docLen, docLen <= fallbackFullValueLimit,
                   let full = valueString(focused) {
                    if needBefore {
                        textBefore = utf16Slice(full, start: beforeStart, end: loc)
                    }
                    if needAfter {
                        textAfter = utf16Slice(full, start: afterStart, end: afterStart + afterLen)
                    }
                }
            } else if let docLen, docLen > 0, docLen <= fallbackFullValueLimit,
                      focusedRole != "AXWindow", focusedRole != "AXApplication" {
                textBefore = valueString(focused)
            }
        }

        let activeWindow = focused.flatMap(window) ?? focusedWindow()
        let windowTitle = activeWindow.flatMap(title)
        let siteURL = browserURL()

        var visibleText: String?
        if mode == .window, let activeWindow {
            visibleText = collectVisibleText(
                in: activeWindow,
                excluding: focused,
                maxNodes: maxNodes,
                budget: budget,
                now: now,
                role: role,
                subrole: subrole,
                numberOfCharacters: numberOfCharacters,
                stringForRange: stringForRange,
                valueString: valueString,
                title: title,
                children: children,
                isSameNode: isSameNode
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

    // MARK: - Private

    private nonisolated static func collectVisibleText<Node>(
        in root: Node,
        excluding focused: Node?,
        maxNodes: Int,
        budget: Duration,
        now: () -> ContinuousClock.Instant,
        role: (Node) -> String?,
        subrole: (Node) -> String?,
        numberOfCharacters: (Node) -> Int?,
        stringForRange: (Node, CFRange) -> String?,
        valueString: (Node) -> String?,
        title: (Node) -> String?,
        children: (Node) -> [Node],
        isSameNode: (Node, Node) -> Bool
    ) -> String? {
        guard maxNodes > 0 else { return nil }
        let deadline = now().advanced(by: budget)
        var queue = Array(children(root).suffix(maxNodes))
        var index = 0
        var visited = 0
        var snippets: [String] = []

        while index < queue.count, visited < maxNodes, now() < deadline {
            let node = queue[index]
            index += 1
            visited += 1

            if let focused, isSameNode(node, focused) { continue }
            let nodeRole = role(node)
            let nodeSubrole = subrole(node)
            if ContextSanitizer.isBlocked(bundleID: nil, role: nodeRole, subrole: nodeSubrole) { continue }
            if let nodeRole, skippedContainerRoles.contains(nodeRole) { continue }

            if nodeRole == "AXStaticText" || nodeRole == "AXTextArea" {
                let raw: String?
                if nodeRole == "AXTextArea", let count = numberOfCharacters(node), count > fallbackFullValueLimit {
                    let start = max(0, count - visibleTextLimit)
                    raw = stringForRange(node, CFRange(location: start, length: count - start))
                } else {
                    let value = valueString(node)
                    if let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        raw = value
                    } else if nodeRole == "AXStaticText" {
                        raw = title(node)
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
                let kids = children(node)
                if !kids.isEmpty {
                    queue.append(contentsOf: kids.suffix(remaining))
                }
            }
        }

        guard !snippets.isEmpty else { return nil }
        return snippets.joined(separator: "\n")
    }

    private nonisolated static func children(of element: AXUIElement) -> [AXUIElement] {
        guard let raw = Inserter.rawAttribute(element, kAXChildrenAttribute as String) as? [AnyObject] else {
            return []
        }
        var result: [AXUIElement] = []
        let slice = raw.suffix(windowWalkMaxNodes)
        result.reserveCapacity(slice.count)
        for item in slice where CFGetTypeID(item) == AXUIElementGetTypeID() {
            result.append(item as! AXUIElement)
        }
        return result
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
