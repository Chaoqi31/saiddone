import Foundation

/// Deterministic cleanup of common ASR hallucinations (Whisper/Qwen emit these on silence/noise),
/// applied to every transcript before polish so the LLM sees clean input.
public enum ASRCleanup {
    /// Phrases Whisper-family models hallucinate on silence — never real dictation. Simplified + Traditional.
    static let hallucinations: [String] = [
        "谢谢大家观看", "謝謝大家觀看", "谢谢大家", "謝謝大家",
        "谢谢观看", "謝謝觀看", "谢谢收看", "謝謝收看",
        "谢谢你的观看", "謝謝你的觀看",
        "请不吝点赞订阅转发打赏支持明镜与点点栏目", "请不吝点赞订阅转发打赏",
        "請不吝點贊訂閱轉發打賞支持明鏡與點點欄目", "請不吝點贊訂閱轉發打賞",
        "请点赞订阅", "請點贊訂閱",
        "明镜与点点栏目", "明鏡與點點欄目",
    ]

    private static let hallucinationUTF8: [[UInt8]] = hallucinations.map { Array($0.utf8) }
    private static let watchingASCII: [UInt8] = Array("watching".utf8)
    private static let amaraASCII: [UInt8] = Array("amara.org".utf8)
    private static let subtitleUTF8: [UInt8] = Array("字幕".utf8)

    private static let asciiHallucinations = try! NSRegularExpression(
        pattern: "thanks?\\s+for\\s+watching|thank\\s+you\\s+for\\s+watching",
        options: [.caseInsensitive]
    )

    private static let cjkWatermarkPatterns: [NSRegularExpression] = [
        "(?:^|(?<=[，,。.!！?？\\n\\s]))(?:本|中文|英文)?字幕由(?:[^，,。.!！?？\\n]|\\.(?=[A-Za-z])){1,30}?(?:提供|制作|製作|翻译|翻譯|整理)(?=$|[，,。.!！?？\\n\\s])",
        "(?:^|(?<=[，,。.!！?？\\n\\s]))(?:中文)?字幕(?:志愿者|志願者)(?:[:：\\s]+(?:[^，,。.!！?？\\n]|\\.(?=[A-Za-z])){1,20})?(?=$|[，,。.!！?？\\n\\s])",
        "(?:^|(?<=[，,。.!！?？\\n\\s]))本字幕(?:仅供|僅供)[^，,。.!！?？\\n]{1,25}(?=$|[，,。.!！?？\\n\\s])",
    ].map { try! NSRegularExpression(pattern: $0) }

    private static let amaraWatermarkPattern = try! NSRegularExpression(
        pattern: "(?:^|(?<=[,.!?\\n\\s]))(?:subtitles|captions|translated)\\s+by\\s+amara\\.org(?=$|[,.!?\\n\\s])",
        options: [.caseInsensitive]
    )

    private static let multiSpace = try! NSRegularExpression(pattern: "\\s{2,}")

    static let trailingPoliteCJK: [String] = ["谢谢你", "謝謝你", "谢谢", "謝謝"]
    static let trailingPoliteLatin: [String] = ["thank you", "thanks"]

    private static let trailingPoliteCJKScalars: [[UnicodeScalar]] = trailingPoliteCJK.map { Array($0.unicodeScalars) }
    private static let trailingPoliteLatinASCII: [[UInt8]] = trailingPoliteLatin.map { Array($0.utf8) }

    public static func strip(_ text: String) -> String {
        guard !text.isEmpty else { return text }

        // Single fast UTF-8 scan to skip expensive regexes and substring loops on clean text.
        var str = text
        let flags = str.withUTF8 { scanFlags($0) }

        var t = str
        if flags.hasHallucinationStarter {
            t = stripHallucinationsUTF8(t)
        }
        if flags.hasWatching {
            let range = NSRange(t.startIndex..., in: t)
            t = asciiHallucinations.stringByReplacingMatches(in: t, range: range, withTemplate: "")
        }
        if flags.hasSubtitle {
            for regex in cjkWatermarkPatterns {
                let range = NSRange(t.startIndex..., in: t)
                t = regex.stringByReplacingMatches(in: t, range: range, withTemplate: "")
            }
        }
        if flags.hasAmara {
            let range = NSRange(t.startIndex..., in: t)
            t = amaraWatermarkPattern.stringByReplacingMatches(in: t, range: range, withTemplate: "")
        }

        // Collapse whitespace and trim stray separators left behind.
        var checkWS = t
        let needsWSCollapse = checkWS.withUTF8 { hasMultiSpaceOrBreak($0) }
        if needsWSCollapse {
            t = collapseWhitespace(checkWS)
        }

        let trimmed = stripTrailingArtifacts(t)
        return String(trimScalars(trimmed, where: isFinalTrimScalar))
    }

    private struct ScanFlags {
        var hasHallucinationStarter = false
        var hasWatching = false
        var hasSubtitle = false
        var hasAmara = false
    }

    private static func scanFlags(_ buf: UnsafeBufferPointer<UInt8>) -> ScanFlags {
        var flags = ScanFlags()
        let n = buf.count
        var i = 0
        while i < n {
            let b = buf[i]
            if b == 0xE8 {
                // 谢 (E8 B0 A2), 謝 (E8 AC 9D), 请 (E8 AF B7), 請 (E8 AB 8B)
                if !flags.hasHallucinationStarter && i + 2 < n {
                    let b1 = buf[i + 1], b2 = buf[i + 2]
                    if (b1 == 0xB0 && b2 == 0xA2) || (b1 == 0xAC && b2 == 0x9D)
                        || (b1 == 0xAF && b2 == 0xB7) || (b1 == 0xAB && b2 == 0x8B) {
                        flags.hasHallucinationStarter = true
                    }
                }
            } else if b == 0xE6 {
                // 明 (E6 98 8E)
                if !flags.hasHallucinationStarter && i + 2 < n && buf[i + 1] == 0x98 && buf[i + 2] == 0x8E {
                    flags.hasHallucinationStarter = true
                }
            } else if b == 0xE5 {
                // 字幕 (E5 AD 97 E5 B9 95)
                if !flags.hasSubtitle && i + 5 < n
                    && buf[i + 1] == 0xAD && buf[i + 2] == 0x97
                    && buf[i + 3] == 0xE5 && buf[i + 4] == 0xB9 && buf[i + 5] == 0x95 {
                    flags.hasSubtitle = true
                }
            } else if b == 0x77 || b == 0x57 { // 'w' / 'W'
                if !flags.hasWatching && matchesASCIICaseInsensitive(buf, at: i, pattern: watchingASCII) {
                    flags.hasWatching = true
                }
            } else if b == 0x61 || b == 0x41 { // 'a' / 'A'
                if !flags.hasAmara && matchesASCIICaseInsensitive(buf, at: i, pattern: amaraASCII) {
                    flags.hasAmara = true
                }
            }
            i += 1
        }
        return flags
    }

    @inline(__always)
    private static func asciiLower(_ b: UInt8) -> UInt8 {
        (b >= 65 && b <= 90) ? (b &+ 32) : b
    }

    private static func matchesASCIICaseInsensitive(_ buf: UnsafeBufferPointer<UInt8>, at start: Int, pattern: [UInt8]) -> Bool {
        let len = pattern.count
        guard start + len <= buf.count else { return false }
        for k in 0..<len where asciiLower(buf[start + k]) != pattern[k] {
            return false
        }
        return true
    }

    private static func stripHallucinationsUTF8(_ text: String) -> String {
        var str = text
        return str.withUTF8 { buf in
            var working: [UInt8]?
            for pattern in hallucinationUTF8 {
                if var bytes = working {
                    if removePatternInPlace(&bytes, pattern) {
                        working = bytes
                    }
                } else if let firstPos = findUTF8(buf, pattern) {
                    var bytes: [UInt8] = []
                    bytes.reserveCapacity(buf.count)
                    bytes.append(contentsOf: buf[0..<firstPos])
                    var i = firstPos + pattern.count
                    while i < buf.count {
                        if buf[i] == pattern[0] && matchesUTF8(buf, at: i, pattern: pattern) {
                            i += pattern.count
                        } else {
                            bytes.append(buf[i])
                            i += 1
                        }
                    }
                    working = bytes
                }
            }
            guard let modified = working else { return text }
            return String(decoding: modified, as: UTF8.self)
        }
    }

    private static func findUTF8(_ buf: UnsafeBufferPointer<UInt8>, _ pattern: [UInt8]) -> Int? {
        let pLen = pattern.count
        guard pLen > 0, buf.count >= pLen else { return nil }
        let limit = buf.count - pLen
        let first = pattern[0]
        var i = 0
        while i <= limit {
            if buf[i] == first && matchesUTF8(buf, at: i, pattern: pattern) {
                return i
            }
            i += 1
        }
        return nil
    }

    @inline(__always)
    private static func matchesUTF8(_ buf: UnsafeBufferPointer<UInt8>, at start: Int, pattern: [UInt8]) -> Bool {
        guard start + pattern.count <= buf.count else { return false }
        for k in 1..<pattern.count where buf[start + k] != pattern[k] {
            return false
        }
        return true
    }

    private static func removePatternInPlace(_ bytes: inout [UInt8], _ pattern: [UInt8]) -> Bool {
        let pLen = pattern.count
        let n = bytes.count
        guard pLen > 0, n >= pLen else { return false }
        let first = pattern[0]
        let limit = n - pLen
        var read = 0
        var write = 0
        var changed = false
        while read < n {
            if read <= limit && bytes[read] == first {
                var match = true
                for k in 1..<pLen where bytes[read + k] != pattern[k] {
                    match = false
                    break
                }
                if match {
                    changed = true
                    read += pLen
                    continue
                }
            }
            if changed {
                bytes[write] = bytes[read]
            }
            write += 1
            read += 1
        }
        if changed {
            bytes.removeLast(n - write)
        }
        return changed
    }

    private static func hasMultiSpaceOrBreak(_ buf: UnsafeBufferPointer<UInt8>) -> Bool {
        let n = buf.count
        var i = 0
        while i < n {
            let b = buf[i]
            if b == 0x0A || b == 0x09 { return true }
            if b == 0x20 && i + 1 < n && buf[i + 1] == 0x20 { return true }
            i += 1
        }
        return false
    }

    private static func collapseWhitespace(_ text: String) -> String {
        var str = text
        let asciiOnlyWS = str.withUTF8 { buf -> Bool in
            // Check for any non-ASCII whitespace lead bytes (U+00A0 C2 A0, U+2000..E2, U+3000 E3 80 80, etc.).
            // If any exist, defer to ICU multiSpace regex for 100% parity.
            var i = 0
            while i < buf.count {
                let b = buf[i]
                if b == 0xC2 && i + 1 < buf.count && buf[i + 1] == 0xA0 { return false }
                if b == 0xE2 && i + 2 < buf.count && buf[i + 1] == 0x80 { return false }
                if b == 0xE3 && i + 2 < buf.count && buf[i + 1] == 0x80 && buf[i + 2] == 0x80 { return false }
                i += 1
            }
            return true
        }
        guard asciiOnlyWS else {
            let range = NSRange(str.startIndex..., in: str)
            return multiSpace.stringByReplacingMatches(in: str, range: range, withTemplate: " ")
        }
        return str.withUTF8 { buf in
            var out: [UInt8] = []
            out.reserveCapacity(buf.count)
            var i = 0
            let n = buf.count
            while i < n {
                if isASCIIWS(buf[i]) {
                    let start = i
                    i += 1
                    while i < n && isASCIIWS(buf[i]) { i += 1 }
                    if i - start >= 2 {
                        out.append(0x20)
                    } else {
                        out.append(buf[start])
                    }
                } else {
                    out.append(buf[i])
                    i += 1
                }
            }
            return String(decoding: out, as: UTF8.self)
        }
    }

    @inline(__always)
    private static func isASCIIWS(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C
    }

    @inline(__always)
    private static func isFinalTrimScalar(_ s: UnicodeScalar) -> Bool {
        switch s.value {
        case 0x20, 0x0A, 0x09, 0x2C, 0x2E, 0x3001, 0x3002, 0xFF0C:
            return true
        default:
            return false
        }
    }

    @inline(__always)
    private static func isEdgePunctScalar(_ s: UnicodeScalar) -> Bool {
        switch s.value {
        case 0x20, 0x0A, 0x09, 0x21, 0x2C, 0x2E, 0x3B, 0x3F, 0x7E,
             0x2026, 0x3001, 0x3002, 0xFF01, 0xFF0C, 0xFF1B, 0xFF1F, 0xFF5E:
            return true
        default:
            return false
        }
    }

    @inline(__always)
    private static func isClausePunctScalar(_ s: UnicodeScalar) -> Bool {
        s.value != 0x20 && s.value != 0x09 && isEdgePunctScalar(s)
    }

    private static func trimScalars(_ sub: Substring, where predicate: (UnicodeScalar) -> Bool) -> Substring {
        let scalars = sub.unicodeScalars
        var start = scalars.startIndex
        let endLimit = scalars.endIndex
        while start < endLimit && predicate(scalars[start]) {
            scalars.formIndex(after: &start)
        }
        var end = endLimit
        while end > start {
            let prev = scalars.index(before: end)
            if predicate(scalars[prev]) {
                end = prev
            } else {
                break
            }
        }
        return Substring(scalars[start..<end])
    }

    private static func stripTrailingArtifacts(_ text: String) -> Substring {
        var t = text[...]
        while true {
            let trimmed = trimScalars(t, where: isEdgePunctScalar)
            guard let lastScalar = trimmed.unicodeScalars.last else { break }

            if let stripped = peelTrailingCJK(trimmed, lastScalar: lastScalar)
                ?? peelTrailingLatin(trimmed, lastScalar: lastScalar) {
                t = stripped
            } else {
                break
            }
        }
        return t
    }

    private static func peelTrailingCJK(_ trimmed: Substring, lastScalar: UnicodeScalar) -> Substring? {
        // Quick tail guard: 谢谢你 / 謝謝你 / 谢谢 / 謝謝 all end in 你(0x4F60), 谢(0x8C22), or 謝(0x8B1D).
        let v = lastScalar.value
        guard v == 0x4F60 || v == 0x8C22 || v == 0x8B1D else { return nil }
        let scalars = trimmed.unicodeScalars
        for phrase in trailingPoliteCJKScalars {
            guard let cutIndex = matchSuffixScalars(scalars, phrase) else { continue }
            let prefix = Substring(scalars[..<cutIndex])
            let remainder = trimScalars(prefix, where: isEdgePunctScalar)
            guard !remainder.isEmpty else { continue }
            guard let boundaryChar = prefix.unicodeScalars.last, isEdgePunctScalar(boundaryChar) else { continue }
            return prefix
        }
        return nil
    }

    private static func peelTrailingLatin(_ trimmed: Substring, lastScalar: UnicodeScalar) -> Substring? {
        // Quick tail guard: "thank you" / "thanks" end in u/U or s/S.
        let v = lastScalar.value
        guard v == 0x75 || v == 0x55 || v == 0x73 || v == 0x53 else { return nil }
        let scalars = trimmed.unicodeScalars
        for phrase in trailingPoliteLatinASCII {
            guard let cutIndex = matchSuffixASCII(scalars, phrase) else { continue }
            let prefix = Substring(scalars[..<cutIndex])
            let remainder = trimScalars(prefix, where: isEdgePunctScalar)
            guard !remainder.isEmpty else { continue }
            guard let boundaryChar = prefix.unicodeScalars.last, isEdgePunctScalar(boundaryChar) else { continue }
            // Check clausePunct after trimming trailing spaces/tabs.
            var pEnd = prefix.unicodeScalars.endIndex
            let pStart = prefix.unicodeScalars.startIndex
            while pEnd > pStart {
                let prev = prefix.unicodeScalars.index(before: pEnd)
                let pv = prefix.unicodeScalars[prev].value
                if pv == 0x20 || pv == 0x09 {
                    pEnd = prev
                } else {
                    break
                }
            }
            guard pEnd > pStart else { continue }
            let punct = prefix.unicodeScalars[prefix.unicodeScalars.index(before: pEnd)]
            guard isClausePunctScalar(punct) else { continue }
            return prefix
        }
        return nil
    }

    private static func matchSuffixScalars(_ scalars: Substring.UnicodeScalarView, _ suffix: [UnicodeScalar]) -> String.Index? {
        var idx = scalars.endIndex
        for expected in suffix.reversed() {
            guard idx > scalars.startIndex else { return nil }
            scalars.formIndex(before: &idx)
            if scalars[idx] != expected { return nil }
        }
        return idx
    }

    private static func matchSuffixASCII(_ scalars: Substring.UnicodeScalarView, _ suffixLower: [UInt8]) -> String.Index? {
        var idx = scalars.endIndex
        for expected in suffixLower.reversed() {
            guard idx > scalars.startIndex else { return nil }
            scalars.formIndex(before: &idx)
            let val = scalars[idx].value
            guard val <= 0x7F, asciiLower(UInt8(val)) == expected else { return nil }
        }
        return idx
    }
}
