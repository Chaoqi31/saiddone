import Foundation

/// How much surrounding context SaidDone reads via Accessibility while you speak.
public enum ScreenContextMode: String, Codable, CaseIterable, Sendable {
    case off, cursor, window
}

/// Sanitized, bounded snapshot of what the user is looking at when dictation starts.
/// Placed in the USER message (never `system`) so cloud prompt-prefix caches and local MLX KV caches stay hot.
public struct ActiveContext: Equatable, Sendable {
    public var appName: String?
    public var windowTitle: String?
    public var siteDomain: String?
    public var textBeforeCaret: String?
    public var textAfterCaret: String?
    public var visibleText: String?
    public var entities: [String]

    public init(
        appName: String? = nil,
        windowTitle: String? = nil,
        siteDomain: String? = nil,
        textBeforeCaret: String? = nil,
        textAfterCaret: String? = nil,
        visibleText: String? = nil,
        entities: [String] = []
    ) {
        self.appName = appName
        self.windowTitle = windowTitle
        self.siteDomain = siteDomain
        self.textBeforeCaret = textBeforeCaret
        self.textAfterCaret = textAfterCaret
        self.visibleText = visibleText
        self.entities = entities
    }

    public static let empty = ActiveContext()

    public var isEmpty: Bool {
        appName == nil
            && windowTitle == nil
            && siteDomain == nil
            && textBeforeCaret == nil
            && textAfterCaret == nil
            && visibleText == nil
            && entities.isEmpty
    }

    /// Compact `<context>` XML block containing only non-empty fields, ready to prepend to the user prompt.
    public var promptBlock: String? {
        var lines: [String] = []
        if let appName, !appName.isEmpty { lines.append("app: \(Self.neutralizeTags(appName))") }
        if let windowTitle, !windowTitle.isEmpty { lines.append("window: \(Self.neutralizeTags(windowTitle))") }
        if let siteDomain, !siteDomain.isEmpty { lines.append("site: \(Self.neutralizeTags(siteDomain))") }
        if let textBeforeCaret, !textBeforeCaret.isEmpty {
            lines.append("before_cursor: \(Self.neutralizeTags(textBeforeCaret))")
        }
        if let textAfterCaret, !textAfterCaret.isEmpty {
            lines.append("after_cursor: \(Self.neutralizeTags(textAfterCaret))")
        }
        if let visibleText, !visibleText.isEmpty {
            lines.append("visible_window: \(Self.neutralizeTags(visibleText))")
        }
        guard !lines.isEmpty else { return nil }
        return "<context>\n" + lines.joined(separator: "\n") + "\n</context>"
    }

    private static func neutralizeTags(_ text: String) -> String {
        guard text.contains("<") else { return text }
        return text
            .replacingOccurrences(of: "</context>", with: "&lt;/context&gt;", options: .caseInsensitive)
            .replacingOccurrences(of: "<context>", with: "&lt;context&gt;", options: .caseInsensitive)
    }
}

/// Pure privacy boundary for screen and cursor context: blocks password managers and secure text fields,
/// redacts secret shapes, caps lengths toward the caret/most-recent content, and extracts high-signal entities.
public enum ContextSanitizer {
    public static let maxAppNameLength = 80
    public static let maxWindowTitleLength = 120
    public static let maxBeforeCaretLength = 300
    public static let maxAfterCaretLength = 100
    public static let maxVisibleTextLength = 500
    public static let maxEntities = 12

    public static let blockedBundleIDs: Set<String> = [
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.agilebits.onepassword-osx",
        "com.bitwarden.desktop",
        "com.apple.keychainaccess",
        "org.keepassxc.keepassxc",
        "com.dashlane.Dashlane",
        "com.lastpass.LastPass",
        "in.sinew.Enpass-Desktop",
        "com.outercorner.secrets",
        "com.apple.Passwords",
    ]

    private static let blockedBundleIDsLowercased: Set<String> = Set(blockedBundleIDs.map { $0.lowercased() })

    public static func isBlocked(bundleID: String?, role: String?, subrole: String?) -> Bool {
        if let bundleID, blockedBundleIDsLowercased.contains(bundleID.lowercased()) {
            return true
        }
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" {
            return true
        }
        return false
    }

    public static func redactSecrets(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var output = text
        for (regex, template) in secretRules {
            let range = NSRange(location: 0, length: (output as NSString).length)
            output = regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: template)
        }
        return output
    }

    public static func sanitize(
        appName: String?,
        bundleID: String?,
        windowTitle: String?,
        siteDomain: String?,
        textBeforeCaret: String?,
        textAfterCaret: String?,
        visibleText: String?,
        isSecureField: Bool
    ) -> ActiveContext {
        guard !isSecureField, !isBlocked(bundleID: bundleID, role: nil, subrole: nil) else {
            return .empty
        }

        let cleanApp = sanitizeSingleLine(appName, maxLength: maxAppNameLength)
        let cleanWindow = sanitizeSingleLine(windowTitle, maxLength: maxWindowTitleLength)
        let cleanSite = Personalization.host(siteDomain)
        let cleanBefore = sanitizeBeforeCaret(textBeforeCaret)
        let cleanAfter = sanitizeAfterCaret(textAfterCaret)
        let cleanVisible = sanitizeVisibleText(visibleText)

        let entities = extractEntities(
            from: [cleanBefore, cleanAfter, cleanWindow, cleanVisible],
            limit: maxEntities
        )

        return ActiveContext(
            appName: cleanApp,
            windowTitle: cleanWindow,
            siteDomain: cleanSite,
            textBeforeCaret: cleanBefore,
            textAfterCaret: cleanAfter,
            visibleText: cleanVisible,
            entities: entities
        )
    }

    /// Extracts up to `limit` deduplicated high-signal terms from already-redacted context strings.
    public static func extractEntities(from texts: [String?], limit: Int = maxEntities) -> [String] {
        guard limit > 0 else { return [] }
        var result: [String] = []
        result.reserveCapacity(limit)
        var seen: Set<String> = []
        seen.reserveCapacity(limit)

        for case let text? in texts where !text.isEmpty {
            let ns = text as NSString
            let matches = entityRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            for match in matches {
                let candidate: String
                let isBackticked: Bool
                let backtickRange = match.range(at: 1)
                if backtickRange.location != NSNotFound {
                    candidate = ns.substring(with: backtickRange).trimmingCharacters(in: .whitespacesAndNewlines)
                    isBackticked = true
                } else {
                    candidate = ns.substring(with: match.range)
                    isBackticked = false
                }
                guard isValidEntity(candidate, isBackticked: isBackticked) else { continue }
                let key = candidate.lowercased()
                if seen.insert(key).inserted {
                    result.append(candidate)
                    if result.count >= limit { return result }
                }
            }
        }
        return result
    }

    // MARK: - Private

    private static func sanitizeSingleLine(_ text: String?, maxLength: Int) -> String? {
        guard let text else { return nil }
        let collapsed = redactSecrets(text)
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count <= maxLength { return collapsed }
        return String(collapsed.prefix(maxLength)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Keeps the suffix closest to the caret and preserves trailing whitespace so spacing/capitalization stay visible.
    private static func sanitizeBeforeCaret(_ text: String?) -> String? {
        guard let text else { return nil }
        let normalized = normalizeNewlines(redactSecrets(text))
        guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        if normalized.count <= maxBeforeCaretLength { return normalized }
        return String(normalized.suffix(maxBeforeCaretLength))
    }

    /// Keeps the prefix closest to the caret and preserves leading whitespace/punctuation right after the caret.
    private static func sanitizeAfterCaret(_ text: String?) -> String? {
        guard let text else { return nil }
        let normalized = normalizeNewlines(redactSecrets(text))
        guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        if normalized.count <= maxAfterCaretLength { return normalized }
        return String(normalized.prefix(maxAfterCaretLength))
    }

    /// Keeps the trailing (most recent) visible window text.
    private static func sanitizeVisibleText(_ text: String?) -> String? {
        guard let text else { return nil }
        let normalized = collapseBlankLines(normalizeNewlines(redactSecrets(text)))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        if normalized.count <= maxVisibleTextLength { return normalized }
        return String(normalized.suffix(maxVisibleTextLength)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizeNewlines(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private static func collapseBlankLines(_ text: String) -> String {
        let range = NSRange(location: 0, length: (text as NSString).length)
        return excessNewlinesRegex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "\n\n")
    }

    private static func isValidEntity(_ token: String, isBackticked: Bool) -> Bool {
        guard token.count >= 2, token.count <= 48 else { return false }
        guard !token.localizedCaseInsensitiveContains("redacted") else { return false }
        if isBackticked {
            guard token.count <= 36, !token.contains(where: \.isNewline) else { return false }
            let words = token.split(whereSeparator: \.isWhitespace)
            guard words.count <= 2, token.contains(where: \.isLetter) else { return false }
            return true
        }
        let upper = token.uppercased()
        if token == upper, acronymStopwords.contains(upper) { return false }
        if hyphenStopwords.contains(token.lowercased()) { return false }
        return true
    }

    private static let excessNewlinesRegex = try! NSRegularExpression(pattern: "\n{3,}")

    private static let secretRules: [(NSRegularExpression, String)] = [
        // API keys: OpenAI/Anthropic/DeepSeek/OpenRouter, Tavily, Groq, GitHub, Hugging Face, Google, Zhipu.
        (
            try! NSRegularExpression(
                pattern: #"(?<![A-Za-z0-9_-])(?:sk-(?:proj-|svcacct-|or-v1-|ant-api[0-9]{2}-)?[A-Za-z0-9_-]{16,}|tvly-(?:dev-|prod-)?[A-Za-z0-9_-]{12,}|gsk_[A-Za-z0-9_-]{16,}|ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|hf_[A-Za-z0-9]{16,}|AIza[0-9A-Za-z_-]{20,})(?![A-Za-z0-9_-])|(?<![0-9a-fA-F])[0-9a-fA-F]{32}\.[A-Za-z0-9_-]{10,}(?![A-Za-z0-9_-])"#
            ),
            "[REDACTED]"
        ),
        // Bearer / Basic authorization headers (guards against common English prose like "Basic authentication").
        (
            try! NSRegularExpression(
                pattern: #"\b((?i:Bearer))[ \t]+(?!\[REDACTED\])(?:(?=[A-Za-z0-9._~+/=-]*(?:[0-9._~+/=-]|[A-Z]))[A-Za-z0-9._~+/=-]{8,}|[a-z]{16,})"#
            ),
            "$1 [REDACTED]"
        ),
        (
            try! NSRegularExpression(
                pattern: #"\b((?i:Basic))[ \t]+(?!\[REDACTED\])(?=[A-Za-z0-9+/=]*(?:[0-9+/=]|[A-Z]))[A-Za-z0-9+/=]{8,}"#
            ),
            "$1 [REDACTED]"
        ),
        // Quoted and unquoted password / token / secret / apikey assignments.
        (
            try! NSRegularExpression(
                pattern: #"(?i)\b([A-Za-z0-9_.-]*(?:password|passwd|pwd|token|secret|api[_-]?key)[A-Za-z0-9_.-]*["']?[ \t]*[:=][ \t]*)(["'])(?!\[REDACTED\]\2)([^"'\n\r]+)\2"#
            ),
            "$1$2[REDACTED]$2"
        ),
        (
            try! NSRegularExpression(
                pattern: #"(?i)\b([A-Za-z0-9_.-]*(?:password|passwd|pwd|token|secret|api[_-]?key)[A-Za-z0-9_.-]*[ \t]*[:=][ \t]*)(?!\[REDACTED\])([^\s"',;}\])]+)"#
            ),
            "$1[REDACTED]"
        ),
        // 16-digit payment card numbers (contiguous, space-separated, or hyphen-separated).
        (
            try! NSRegularExpression(
                pattern: #"(?<!\d)(?:\d{4}-\d{4}-\d{4}-\d{4}|\d{4} \d{4} \d{4} \d{4}|\d{16})(?!\d)"#
            ),
            "[REDACTED]"
        ),
    ]

    private static let entityRegex = try! NSRegularExpression(
        pattern: [
            #"`([^`\n\r]{2,40})`"#,
            #"(?<![A-Za-z0-9_])@[A-Za-z][A-Za-z0-9_.-]{1,30}(?<![.-])"#,
            #"(?<![A-Za-z0-9_-])[A-Za-z][A-Za-z0-9]*(?:_[A-Za-z0-9]+)+(?![A-Za-z0-9_-])"#,
            #"(?<![A-Za-z0-9_-])[A-Za-z][A-Za-z0-9]*(?:-[A-Za-z0-9]+)+(?![A-Za-z0-9_-])"#,
            #"(?<![A-Za-z0-9_])(?:[a-z]+[A-Z][A-Za-z0-9]*|[A-Z]+[a-z]+[A-Z][A-Za-z0-9]*|[A-Z]{2,}[a-z][A-Za-z0-9]*)(?![A-Za-z0-9_])"#,
            #"(?<![A-Za-z0-9_])[A-Z]{2,8}(?![A-Za-z0-9_])"#,
        ].joined(separator: "|")
    )

    private static let acronymStopwords: Set<String> = [
        "THE", "AND", "FOR", "NOT", "YOU", "ARE", "BUT", "ALL", "CAN", "NEW", "NOW", "GET", "HAS", "WAS",
        "ONE", "TWO", "OUT", "OUR", "ITS", "MAY", "USE", "HOW", "WHO", "WHY", "YES", "NO", "OK", "AM", "PM",
        "IS", "IN", "ON", "AT", "TO", "OF", "OR", "AS", "BY", "IF", "IT", "MY", "WE", "US", "UP", "SO",
        "DO", "GO", "BE", "HE", "ME", "AN", "REDACTED", "EMPTY", "TODO", "FIXME", "NOTE", "WARN", "INFO",
        "TRUE", "FALSE", "NULL", "NONE", "EDIT", "ANSWER",
    ]

    private static let hyphenStopwords: Set<String> = [
        "e-mail", "co-op", "re-run", "up-to-date", "non-empty", "well-known", "built-in", "real-time",
        "follow-up", "end-to-end", "high-level", "low-level", "long-term", "short-term", "open-source",
        "hands-free", "on-device", "check-in", "sign-in", "opt-in",
    ]
}
