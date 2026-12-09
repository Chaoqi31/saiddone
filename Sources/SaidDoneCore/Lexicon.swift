import Foundation

/// A word or name the user wants spelled their way: "Vercel", "SaidDone", "张三".
public struct Term: Codable, Identifiable, Hashable, Sendable {
    public enum Origin: String, Codable, Sendable {
        case manual
        /// Added automatically after the user corrected an insertion.
        case learned
    }

    public let id: UUID
    public var text: String
    /// Known mishearings. On manual terms they are replaced deterministically after transcription.
    public var misheard: [String]
    public var origin: Origin
    public var added: Date

    public init(id: UUID = UUID(), text: String, misheard: [String] = [], origin: Origin, added: Date) {
        self.id = id
        self.text = text
        self.misheard = misheard
        self.origin = origin
        self.added = added
    }

    /// The form every term and variant is stored in: one line, no CSV separators.
    public static func clean(_ text: String) -> String? {
        let cleaned = text.components(separatedBy: CharacterSet(charactersIn: ",|\n\r\t")).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Case is part of the spelling only for mixed-case or long all-caps terms ("iPhone", "GitHub", "JSON").
    /// "Apple" or "US" would wrongly capitalize ordinary words, so those are left to the AI step.
    var fixesCasing: Bool {
        var hasUpper = false
        var hasUpperAfterFirst = false
        var hasLower = false
        var letterCount = 0
        for ch in text where ch.isLetter {
            letterCount += 1
            if ch.isUppercase {
                hasUpper = true
                if letterCount > 1 { hasUpperAfterFirst = true }
            } else if ch.isLowercase {
                hasLower = true
            }
        }
        return hasUpper && hasUpperAfterFirst && (hasLower || letterCount >= 3)
    }
}

/// A word the user changed after it was inserted.
public struct Correction: Hashable, Sendable {
    public var heard: String
    public var meant: String

    public init(heard: String, meant: String) {
        self.heard = heard
        self.meant = meant
    }
}

/// The personal dictionary. One term list, three uses: recognition hints for the speech engine, the term list in the
/// AI prompt, and a deterministic correction pass before the AI step.
public struct Lexicon: Codable, Equatable, Sendable {
    public var terms: [Term]

    public init(terms: [Term] = []) { self.terms = terms }

    /// Replaces known mishearings of manual terms and fixes the casing of case-sensitive terms, in one pass so a
    /// replacement is never itself replaced. ASCII matches whole words only; CJK has no word boundaries and matches
    /// anywhere. The longest variant wins where two overlap.
    public func correct(_ text: String) -> String {
        guard !terms.isEmpty, !text.isEmpty else { return text }
        return LexiconCache.shared.compiled(for: terms).correct(text)
    }

    /// Words the speech engine should expect. Bounded: a long Whisper prompt makes it invent vocabulary on
    /// near-silence.
    public func recognitionHints(limit: Int = 40) -> [String] {
        guard !terms.isEmpty, limit > 0 else { return [] }
        let ranked = LexiconCache.shared.compiled(for: terms).rankedTexts
        return ranked.count <= limit ? ranked : Array(ranked.prefix(limit))
    }

    /// Canonical spellings for the AI prompt.
    public func promptTerms(limit: Int = 150) -> [String] {
        guard !terms.isEmpty, limit > 0 else { return [] }
        let ranked = LexiconCache.shared.compiled(for: terms).rankedTexts
        return ranked.count <= limit ? ranked : Array(ranked.prefix(limit))
    }

    /// Adds a manual term, or merges into the term with the same spelling (which then becomes manual).
    @discardableResult
    public mutating func add(_ text: String, misheard: [String] = [], at date: Date) -> Term? {
        guard let text = Term.clean(text) else { return nil }
        let variants = misheard.compactMap(Term.clean)
        if let index = index(of: text) {
            terms[index].text = text
            terms[index].origin = .manual
            merge(variants, into: index)
            return terms[index]
        }
        let term = Term(text: text, misheard: dedupe(variants, excluding: text), origin: .manual, added: date)
        terms.append(term)
        return term
    }

    /// Records corrections as learned terms. Never overrides a manual term's spelling and never turns another
    /// term's spelling into a mishearing. Returns the terms that changed.
    @discardableResult
    public mutating func learn(_ corrections: [Correction], at date: Date) -> [Term] {
        var touched: [UUID] = []
        for correction in corrections {
            guard let heard = Term.clean(correction.heard), let meant = Term.clean(correction.meant),
                  heard != meant, index(of: heard) == nil || heard.lowercased() == meant.lowercased() else { continue }
            if let index = index(of: meant) {
                let before = terms[index]
                merge([heard], into: index)
                if terms[index] != before { touched.append(terms[index].id) }
            } else {
                let term = Term(text: meant, misheard: [heard], origin: .learned, added: date)
                terms.append(term)
                touched.append(term.id)
            }
        }
        return terms.filter { touched.contains($0.id) }
    }

    public mutating func remove(_ id: Term.ID) { terms.removeAll { $0.id == id } }

    /// Rewrites a term's spelling and mishearings, which makes it manual. Renaming it to another term's spelling
    /// merges the two. Returns false when the new spelling is empty.
    @discardableResult
    public mutating func edit(_ id: Term.ID, text: String, misheard: [String]) -> Bool {
        guard let text = Term.clean(text), let index = terms.firstIndex(where: { $0.id == id }) else { return false }
        let variants = misheard.compactMap(Term.clean)
        if let other = self.index(of: text), other != index {
            terms[other].origin = .manual
            merge(variants, into: other)
            terms.remove(at: index)
        } else {
            terms[index].text = text
            terms[index].origin = .manual
            terms[index].misheard = dedupe(variants, excluding: text)
        }
        return true
    }

    /// One term per line: `term` or `term,misheard|misheard`. Merges into existing terms. Returns the number of
    /// lines imported.
    @discardableResult
    public mutating func importCSV(_ text: String, at date: Date) -> Int {
        var count = 0
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
            let misheard = fields.count > 1 ? fields[1].split(separator: "|").map(String.init) : []
            if add(String(fields[0]), misheard: misheard, at: date) != nil { count += 1 }
        }
        return count
    }

    public func exportCSV() -> String {
        terms.map { term in
            term.misheard.isEmpty ? term.text : term.text + "," + term.misheard.joined(separator: "|")
        }.joined(separator: "\n") + (terms.isEmpty ? "" : "\n")
    }

    /// Word swaps between what was inserted and what the user left after editing it. Only confident, term-like
    /// changes count: one-for-one Latin swaps (at most 5) where the new spelling has a capital or digit
    /// ("Verso" → "Vercel"), casing fixes ("github" → "GitHub"), and single-span 2–4 char CJK proper-noun
    /// phonetic substitutions in matching surrounding context ("非舒" → "飞书"). General rewrites are ignored.
    public static func corrections(inserted: String, edited: String) -> [Correction] {
        let before = latinWords(inserted), after = latinWords(edited)
        let beforeSet = Set(before.map { $0.lowercased() }), afterSet = Set(after.map { $0.lowercased() })
        let removed = before.filter { !afterSet.contains($0.lowercased()) }
        let added = after.filter { !beforeSet.contains($0.lowercased()) }
        var found: [Correction]
        if !removed.isEmpty, removed.count == added.count, removed.count <= 5 {
            found = zip(removed, added)
                .filter { heard, meant in heard.count >= 2 && meant.contains { $0.isUppercase || $0.isNumber } }
                .map { Correction(heard: $0, meant: $1) } + casingFixes(before, after)
        } else {
            found = casingFixes(before, after)
        }
        if found.isEmpty, let cjk = cjkCorrection(inserted: inserted, edited: edited) {
            found.append(cjk)
        }
        return found
    }

    // MARK: - Private

    private func index(of text: String) -> Int? {
        let key = text.lowercased()
        return terms.firstIndex { $0.text.lowercased() == key }
    }

    private mutating func merge(_ variants: [String], into index: Int) {
        terms[index].misheard = dedupe(terms[index].misheard + variants, excluding: terms[index].text)
    }

    private func dedupe(_ variants: [String], excluding text: String) -> [String] {
        var seen: Set<String> = [text]
        return variants.filter { seen.insert($0).inserted }
    }

    /// Same word, new casing ("github" → "GitHub").
    private static func casingFixes(_ before: [String], _ after: [String]) -> [Correction] {
        guard before.count == after.count else { return [] }
        return zip(before, after)
            .filter { $0 != $1 && $0.lowercased() == $1.lowercased() }
            .map { Correction(heard: $0, meant: $1) }
    }

    private static let latinWord = try! NSRegularExpression(pattern: "[A-Za-z][A-Za-z0-9.+#-]*")

    private static func latinWords(_ text: String) -> [String] {
        let source = text as NSString
        return latinWord.matches(in: text, range: NSRange(location: 0, length: source.length))
            .map { source.substring(with: $0.range).trimmingCharacters(in: CharacterSet(charactersIn: ".-")) }
            .filter { !$0.isEmpty }
    }

    private static func cjkCorrection(inserted: String, edited: String) -> Correction? {
        guard inserted != edited else { return nil }
        let a = Array(inserted), b = Array(edited)
        var prefix = 0
        while prefix < a.count, prefix < b.count, a[prefix] == b[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < (a.count - prefix), suffix < (b.count - prefix),
              a[a.count - 1 - suffix] == b[b.count - 1 - suffix] {
            suffix += 1
        }
        let heardChars = a[prefix ..< (a.count - suffix)]
        let meantChars = b[prefix ..< (b.count - suffix)]
        guard (2...4).contains(heardChars.count),
              (2...4).contains(meantChars.count),
              abs(heardChars.count - meantChars.count) <= 1,
              heardChars.allSatisfy(isCJK),
              meantChars.allSatisfy(isCJK)
        else { return nil }

        let contextChars = a[..<prefix].filter(\.isLetter).count + a[(a.count - suffix)...].filter(\.isLetter).count
        guard contextChars >= 2 else { return nil }

        let heard = String(heardChars), meant = String(meantChars)
        guard !cjkStopWords.contains(meant), !cjkStopWords.contains(heard) else { return nil }
        guard phoneticallySimilar(heard, meant) else { return nil }
        return Correction(heard: heard, meant: meant)
    }

    private static let cjkStopWords: Set<String> = [
        "因为", "以为", "所以", "但是", "如果", "虽然", "不过", "而且", "或者", "还是",
        "已经", "应该", "必须", "必需", "可以", "不能", "没有", "不是", "就是", "什么",
        "怎么", "为什么", "时候", "这个", "那个", "这些", "那些", "我们", "你们", "他们",
        "自己", "现在", "今天", "明天", "昨天", "一直", "一致", "一下", "一点", "一些",
        "一起", "一样", "权利", "权力",
    ]

    private static func isCJK(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first, character.unicodeScalars.count == 1 else { return false }
        switch scalar.value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2FA1F:
            return true
        default:
            return false
        }
    }

    private static func phoneticallySimilar(_ a: String, _ b: String) -> Bool {
        guard let pa = normalizedPinyin(a), let pb = normalizedPinyin(b) else { return false }
        let dist = editDistance(Array(pa.utf8), Array(pb.utf8))
        let maxLen = max(pa.utf8.count, pb.utf8.count)
        guard maxLen > 0 else { return false }
        return Double(maxLen - dist) / Double(maxLen) >= 0.65
    }

    private static func normalizedPinyin(_ text: String) -> String? {
        guard let latin = text.applyingTransform(.toLatin, reverse: false)?
            .applyingTransform(.stripDiacritics, reverse: false)?
            .lowercased()
        else { return nil }
        let syllables = latin.split(whereSeparator: \.isWhitespace).map { raw -> String in
            var s = String(raw)
            for (from, to) in [("zh", "z"), ("ch", "c"), ("sh", "s")] where s.hasPrefix(from) {
                s = to + s.dropFirst(from.count)
                break
            }
            for (from, to) in [("ing", "in"), ("eng", "en"), ("ang", "an")] where s.hasSuffix(from) {
                s = String(s.dropLast(from.count)) + to
                break
            }
            return s
        }
        let joined = syllables.joined()
        return joined.isEmpty ? nil : joined
    }

    private static func editDistance(_ a: [UInt8], _ b: [UInt8]) -> Int {
        var prev = Array(0...b.count)
        var curr = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            curr[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &curr)
        }
        return prev[b.count]
    }

    /// Constrains a side to a word boundary only when that edge is an ASCII word character, so "c++" still
    /// matches and CJK matches as a substring.
    fileprivate static func bounded(_ literal: String) -> String {
        func isWordCharacter(_ c: Character?) -> Bool {
            guard let c, c.isASCII else { return false }
            return c.isLetter || c.isNumber || c == "_"
        }
        let lead = isWordCharacter(literal.first) ? "(?<![A-Za-z0-9_])" : ""
        let trail = isWordCharacter(literal.last) ? "(?![A-Za-z0-9_])" : ""
        return lead + NSRegularExpression.escapedPattern(for: literal) + trail
    }
}

// MARK: - Compiled Lexicon Cache & Single-Pass UTF-8 Trie Matcher

private final class LexiconCache: @unchecked Sendable {
    static let shared = LexiconCache()

    private struct Entry {
        let terms: [Term]
        let baseAddress: UnsafePointer<Term>?
        let compiled: CompiledLexicon
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private let maxEntries = 8

    func compiled(for terms: [Term]) -> CompiledLexicon {
        let ptr = terms.withUnsafeBufferPointer(\.baseAddress)
        let count = terms.count

        lock.lock()
        // Fast O(1) pointer-identity check: entries retain their [Term] buffer, so any mutation to a caller's
        // copy triggers CoW and changes its baseAddress.
        for i in 0..<entries.count {
            let entry = entries[i]
            if entry.terms.count == count && entry.baseAddress == ptr && ptr != nil {
                let result = entry.compiled
                if i > 0 {
                    entries.remove(at: i)
                    entries.insert(entry, at: 0)
                }
                lock.unlock()
                return result
            }
        }
        // Fallback value-equality check (e.g. freshly decoded identical Lexicon).
        for i in 0..<entries.count {
            let entry = entries[i]
            if entry.terms.count == count && entry.terms == terms {
                let result = entry.compiled
                if i > 0 {
                    entries.remove(at: i)
                    entries.insert(entry, at: 0)
                }
                lock.unlock()
                return result
            }
        }
        lock.unlock()

        let compiled = CompiledLexicon(terms: terms)

        lock.lock()
        // Re-check in case another thread compiled the same terms concurrently.
        for entry in entries where entry.terms.count == count && (entry.baseAddress == ptr || entry.terms == terms) {
            let result = entry.compiled
            lock.unlock()
            return result
        }
        entries.insert(Entry(terms: terms, baseAddress: ptr, compiled: compiled), at: 0)
        if entries.count > maxEntries {
            entries.removeLast()
        }
        lock.unlock()
        return compiled
    }
}

private final class CompiledLexicon: Sendable {
    let rankedTexts: [String]
    private let strategy: Strategy

    private enum Strategy: Sendable {
        case empty
        case utf8Trie(UTF8TrieMatcher)
        case regex(NSRegularExpression, [String: String])
    }

    init(terms: [Term]) {
        self.rankedTexts = terms.sorted { a, b in
            a.origin != b.origin ? a.origin == .manual : a.added > b.added
        }.map(\.text)

        var replacements: [String: String] = [:]
        var literals: [String] = []
        for term in terms {
            var sources = term.origin == .manual ? term.misheard : []
            if term.fixesCasing { sources.append(term.text) }
            for source in sources where !source.isEmpty {
                let key = source.lowercased()
                if replacements[key] == nil {
                    replacements[key] = term.text
                    literals.append(source)
                }
            }
        }
        guard !literals.isEmpty else {
            self.strategy = .empty
            return
        }

        if literals.allSatisfy(Self.isUTF8CaseFoldInvariant) {
            var rules: [(literal: String, replacement: String)] = []
            rules.reserveCapacity(literals.count)
            for literal in literals {
                if let replacement = replacements[literal.lowercased()] {
                    rules.append((literal, replacement))
                }
            }
            self.strategy = .utf8Trie(UTF8TrieMatcher(rules: rules))
        } else {
            literals.sort { $0.count > $1.count }
            let pattern = "(?:" + literals.map(Lexicon.bounded).joined(separator: "|") + ")"
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                self.strategy = .regex(regex, replacements)
            } else {
                self.strategy = .empty
            }
        }
    }

    func correct(_ text: String) -> String {
        switch strategy {
        case .empty:
            return text
        case let .utf8Trie(trie):
            return trie.correct(text)
        case let .regex(regex, replacements):
            let source = text as NSString
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: source.length))
            guard !matches.isEmpty else { return text }
            var result = ""
            result.reserveCapacity(text.utf8.count)
            var cursor = 0
            for match in matches {
                let matched = source.substring(with: match.range)
                guard let replacement = replacements[matched.lowercased()] else { continue }
                result += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                result += replacement
                cursor = NSMaxRange(match.range)
            }
            return result + source.substring(from: cursor)
        }
    }

    /// True when every character in `s` has 1:1 UTF-8 ASCII case folding or is caseless Unicode (CJK, digits, symbols),
    /// and its boundary edges are plain single-scalar ASCII or non-ASCII.
    private static func isUTF8CaseFoldInvariant(_ s: String) -> Bool {
        for scalar in s.unicodeScalars {
            if scalar.isASCII { continue }
            let str = String(scalar)
            if str.lowercased() != str || str.uppercased() != str {
                return false
            }
        }
        // Reject rare ASCII-base + combining mark sequences at edges so boundary rules stay exact.
        if let first = s.first, first.unicodeScalars.count > 1, first.unicodeScalars.first?.isASCII == true {
            return false
        }
        if let last = s.last, last.unicodeScalars.count > 1, last.unicodeScalars.first?.isASCII == true {
            return false
        }
        return true
    }
}

/// Single-pass UTF-8 prefix trie with 256-entry root dispatch table and ASCII word-boundary guards.
private final class UTF8TrieMatcher: Sendable {
    private struct Node: Sendable {
        var edges: [(byte: UInt8, next: Int)] = []
        var replacementUTF8: [UInt8]?
        var requiresLead = false
        var requiresTrail = false
    }

    private let rootTable: [Int]
    private let nodes: [Node]

    init(rules: [(literal: String, replacement: String)]) {
        var root = [Int](repeating: 0, count: 256)
        var nodes: [Node] = [Node()] // index 0 is virtual root
        nodes.reserveCapacity(rules.count * 6)

        for (literal, replacement) in rules {
            let utf8 = Array(literal.utf8)
            guard !utf8.isEmpty else { continue }
            let requiresLead = Self.isASCIIWordByte(utf8[0])
            let requiresTrail = Self.isASCIIWordByte(utf8[utf8.count - 1])

            let firstByte = Self.asciiLower(utf8[0])
            var current = root[Int(firstByte)]
            if current == 0 {
                current = nodes.count
                nodes.append(Node())
                root[Int(firstByte)] = current
            }

            var idx = 1
            while idx < utf8.count {
                let b = Self.asciiLower(utf8[idx])
                var found = 0
                for edge in nodes[current].edges where edge.byte == b {
                    found = edge.next
                    break
                }
                if found == 0 {
                    found = nodes.count
                    nodes.append(Node())
                    nodes[current].edges.append((b, found))
                }
                current = found
                idx += 1
            }

            if nodes[current].replacementUTF8 == nil {
                nodes[current].replacementUTF8 = Array(replacement.utf8)
                nodes[current].requiresLead = requiresLead
                nodes[current].requiresTrail = requiresTrail
            }
        }

        self.rootTable = root
        self.nodes = nodes
    }

    func correct(_ text: String) -> String {
        var str = text
        return str.withUTF8 { buf in
            let n = buf.count
            guard n > 0 else { return text }

            var out: [UInt8] = []
            var copiedUntil = 0
            var i = 0

            while i < n {
                let b0 = Self.asciiLower(buf[i])
                let firstNode = rootTable[Int(b0)]
                if firstNode == 0 {
                    i += 1
                    continue
                }

                // If first byte is an ASCII word byte, all literals in this subtree require a leading word boundary.
                let prevIsWord = i > 0 && Self.isASCIIWordByte(buf[i - 1])
                if prevIsWord && Self.isASCIIWordByte(b0) {
                    i += 1
                    continue
                }

                var nodeIdx = firstNode
                var j = i + 1
                var bestEnd = 0
                var bestReplacement: [UInt8]?

                while true {
                    let node = nodes[nodeIdx]
                    if let rep = node.replacementUTF8 {
                        let leadOK = !node.requiresLead || !prevIsWord
                        let trailOK = !node.requiresTrail || j == n || !Self.isASCIIWordByte(buf[j])
                        if leadOK && trailOK {
                            bestEnd = j
                            bestReplacement = rep
                        }
                    }
                    guard j < n else { break }
                    let nextByte = Self.asciiLower(buf[j])
                    var nextNode = 0
                    for edge in node.edges where edge.byte == nextByte {
                        nextNode = edge.next
                        break
                    }
                    if nextNode == 0 { break }
                    nodeIdx = nextNode
                    j += 1
                }

                if let rep = bestReplacement {
                    // Skip copying if the slice already equals replacement byte-for-byte.
                    let matchLen = bestEnd - i
                    var identical = matchLen == rep.count
                    if identical {
                        for k in 0..<matchLen where buf[i + k] != rep[k] {
                            identical = false
                            break
                        }
                    }
                    if !identical {
                        if out.isEmpty {
                            out.reserveCapacity(n + 32)
                        }
                        if copiedUntil < i {
                            out.append(contentsOf: buf[copiedUntil..<i])
                        }
                        out.append(contentsOf: rep)
                        copiedUntil = bestEnd
                    }
                    i = bestEnd
                } else {
                    i += 1
                }
            }

            if out.isEmpty {
                return text
            }
            if copiedUntil < n {
                out.append(contentsOf: buf[copiedUntil..<n])
            }
            return String(decoding: out, as: UTF8.self)
        }
    }

    @inline(__always)
    private static func asciiLower(_ b: UInt8) -> UInt8 {
        (b >= 65 && b <= 90) ? (b &+ 32) : b
    }

    @inline(__always)
    private static func isASCIIWordByte(_ b: UInt8) -> Bool {
        (b >= 97 && b <= 122) || (b >= 65 && b <= 90) || (b >= 48 && b <= 57) || b == 95
    }
}
