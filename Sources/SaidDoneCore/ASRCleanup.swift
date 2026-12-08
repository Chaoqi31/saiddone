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

    private static let asciiHallucinations = try! NSRegularExpression(
        pattern: "thanks?\\s+for\\s+watching|thank\\s+you\\s+for\\s+watching",
        options: [.caseInsensitive]
    )

    /// Clause-bounded subtitle credit watermarks so normal speech mentioning "字幕由" / "本字幕" / "字幕志愿者"
    /// is never mangled.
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

    /// Standalone polite phrases Whisper may append on trailing silence. Stripped ONLY when they appear as a
    /// separated trailing fragment after real content — never wiping a whole "谢谢"/"thank you" utterance.
    static let trailingPoliteCJK: [String] = ["谢谢你", "謝謝你", "谢谢", "謝謝"]
    static let trailingPoliteLatin: [String] = ["thank you", "thanks"]

    public static func strip(_ text: String) -> String {
        var t = text
        for phrase in hallucinations where t.contains(phrase) {
            t = t.replacingOccurrences(of: phrase, with: "")
        }
        if t.utf8.contains(UInt8(ascii: "w")) || t.utf8.contains(UInt8(ascii: "W")) {
            let range = NSRange(t.startIndex..., in: t)
            t = asciiHallucinations.stringByReplacingMatches(in: t, range: range, withTemplate: "")
        }
        if t.contains("字幕") {
            for regex in cjkWatermarkPatterns {
                let range = NSRange(t.startIndex..., in: t)
                t = regex.stringByReplacingMatches(in: t, range: range, withTemplate: "")
            }
        }
        if t.range(of: "amara.org", options: .caseInsensitive) != nil {
            let range = NSRange(t.startIndex..., in: t)
            t = amaraWatermarkPattern.stringByReplacingMatches(in: t, range: range, withTemplate: "")
        }
        // Collapse whitespace and trim stray separators left behind.
        if t.contains("  ") || t.contains("\n") || t.contains("\t") {
            let range = NSRange(t.startIndex..., in: t)
            t = multiSpace.stringByReplacingMatches(in: t, range: range, withTemplate: " ")
        }
        t = stripTrailingArtifacts(t)
        return t.trimmingCharacters(in: CharacterSet(charactersIn: " \n\t，,。.、"))
    }

    private static let edgePunct = CharacterSet(charactersIn: " \n\t，,。.、!！?？;；~～…")
    private static let clausePunct = CharacterSet(charactersIn: "\n，,。.、!！?？;；~～…")

    /// Repeatedly peel a separated trailing polite-thanks hallucination off the end, stopping whenever removing it
    /// would wipe the entire utterance.
    private static func stripTrailingArtifacts(_ text: String) -> String {
        var t = text
        var changed = true
        while changed {
            changed = false
            let trimmed = t.trimmingCharacters(in: edgePunct)
            guard !trimmed.isEmpty else { break }

            if let stripped = peelTrailing(trimmed, phrases: trailingPoliteCJK, requirePunctuation: false)
                ?? peelTrailing(trimmed, phrases: trailingPoliteLatin, requirePunctuation: true) {
                t = stripped
                changed = true
            }
        }
        return t
    }

    private static func peelTrailing(_ trimmed: String, phrases: [String], requirePunctuation: Bool) -> String? {
        let lower = trimmed.lowercased()
        for phrase in phrases where lower.hasSuffix(phrase) {
            let prefix = String(trimmed.dropLast(phrase.count))
            let remainder = prefix.trimmingCharacters(in: edgePunct)
            guard !remainder.isEmpty else { continue }
            guard let boundaryChar = prefix.unicodeScalars.last, edgePunct.contains(boundaryChar) else { continue }
            if requirePunctuation {
                let withoutSpaces = prefix.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
                guard let punct = withoutSpaces.unicodeScalars.last, clausePunct.contains(punct) else { continue }
            }
            return prefix
        }
        return nil
    }
}
