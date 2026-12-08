import SwiftUI

/// The Ask Anything answer. Floats over the user's app without taking focus, so Insert pastes where they were.
struct AnswerPanelView: View {
    let panel: AnswerPanel

    var body: some View {
        if let answer = panel.current {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "sparkles").foregroundStyle(.purple)
                    Text(verbatim: answer.question)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                    Button(action: panel.close) { Image(systemName: "xmark") }
                        .buttonStyle(.borderless)
                        .help(tr("Close (Esc)"))
                        .accessibilityLabel(tr("Close"))
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(Self.parseBlocks(answer.text).enumerated()), id: \.offset) { _, block in
                            MarkdownBlockView(block: block)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 360)
                .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button(action: panel.copy) {
                        if panel.copied {
                            Label(tr("Copied"), systemImage: "checkmark")
                        } else {
                            Text(tr("Copy"))
                        }
                    }
                    Button(tr("Insert")) { panel.insert() }
                        .buttonStyle(.borderedProminent)
                }
                .controlSize(.small)
            }
            .padding(16)
            .frame(width: 480)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.white.opacity(0.12)))
            .padding(12)
        }
    }

    enum MarkdownBlock: Equatable {
        case heading(level: Int, text: String)
        case bullet(indent: Int, text: String)
        case numbered(indent: Int, marker: String, text: String)
        case codeBlock(language: String?, code: String)
        case quote(String)
        case paragraph(String)
    }

    /// Parses common block-level Markdown (headings, lists, quotes, fenced code blocks) while keeping inline syntax
    /// for each block's text so `###` and code fences never leak raw syntax into the answer panel.
    static func parseBlocks(_ text: String) -> [MarkdownBlock] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [MarkdownBlock] = []
        var paragraphLines: [String] = []
        var quoteLines: [String] = []
        var index = 0

        func flushParagraph() {
            guard !paragraphLines.isEmpty else { return }
            blocks.append(.paragraph(paragraphLines.joined(separator: "\n")))
            paragraphLines.removeAll()
        }

        func flushQuote() {
            guard !quoteLines.isEmpty else { return }
            blocks.append(.quote(quoteLines.joined(separator: "\n")))
            quoteLines.removeAll()
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                flushParagraph()
                flushQuote()
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                index += 1
                while index < lines.count {
                    if lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        index += 1
                        break
                    }
                    codeLines.append(lines[index])
                    index += 1
                }
                blocks.append(.codeBlock(language: lang.isEmpty ? nil : lang, code: codeLines.joined(separator: "\n")))
                continue
            }

            if trimmed.isEmpty {
                flushParagraph()
                flushQuote()
                index += 1
                continue
            }

            if let heading = parseHeading(trimmed) {
                flushParagraph()
                flushQuote()
                blocks.append(.heading(level: heading.level, text: heading.text))
                index += 1
                continue
            }

            if trimmed.hasPrefix("> ") || trimmed == ">" {
                flushParagraph()
                let content = trimmed == ">" ? "" : String(trimmed.dropFirst(2))
                quoteLines.append(content)
                index += 1
                continue
            } else {
                flushQuote()
            }

            if let bullet = parseBullet(line) {
                flushParagraph()
                blocks.append(.bullet(indent: bullet.indent, text: bullet.text))
                index += 1
                continue
            }

            if let numbered = parseNumbered(line) {
                flushParagraph()
                blocks.append(.numbered(indent: numbered.indent, marker: numbered.marker, text: numbered.text))
                index += 1
                continue
            }

            paragraphLines.append(line)
            index += 1
        }

        flushParagraph()
        flushQuote()
        return blocks
    }

    private static func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
        let hashes = trimmed.prefix { $0 == "#" }
        guard !hashes.isEmpty, hashes.count <= 6 else { return nil }
        let rest = trimmed.dropFirst(hashes.count)
        guard rest.first == " " else { return nil }
        let title = rest.dropFirst().trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return nil }
        return (hashes.count, title)
    }

    private static func parseBullet(_ line: String) -> (indent: Int, text: String)? {
        let spaces = line.prefix { $0 == " " || $0 == "\t" }
        let indent = spaces.reduce(0) { $0 + ($1 == "\t" ? 2 : 1) } / 2
        let rest = line.dropFirst(spaces.count)
        guard let first = rest.first, first == "-" || first == "*" || first == "+",
              rest.dropFirst().first == " "
        else { return nil }
        return (indent, String(rest.dropFirst(2)))
    }

    private static func parseNumbered(_ line: String) -> (indent: Int, marker: String, text: String)? {
        let spaces = line.prefix { $0 == " " || $0 == "\t" }
        let indent = spaces.reduce(0) { $0 + ($1 == "\t" ? 2 : 1) } / 2
        let rest = line.dropFirst(spaces.count)
        let digits = rest.prefix { $0.isNumber }
        guard !digits.isEmpty else { return nil }
        let afterDigits = rest.dropFirst(digits.count)
        guard afterDigits.hasPrefix(". ") else { return nil }
        return (indent, "\(digits).", String(afterDigits.dropFirst(2)))
    }

    /// Bold, italics, inline code and links; line breaks kept as the model wrote them.
    static func render(_ text: String) -> AttributedString {
        guard var attributed = try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) else {
            return AttributedString(text)
        }
        for run in attributed.runs where run.inlinePresentationIntent?.contains(.code) == true {
            attributed[run.range].font = .system(size: 12, design: .monospaced)
            attributed[run.range].backgroundColor = Color.primary.opacity(0.08)
        }
        return attributed
    }
}

private struct MarkdownBlockView: View {
    let block: AnswerPanelView.MarkdownBlock

    var body: some View {
        switch block {
        case let .heading(level, text):
            Text(AnswerPanelView.render(text))
                .font(.system(size: headingSize(level), weight: .semibold))
                .textSelection(.enabled)
                .padding(.top, 2)
        case let .bullet(indent, text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: "•")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(AnswerPanelView.render(text))
                    .font(.system(size: 13))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, CGFloat(indent) * 14)
        case let .numbered(indent, marker, text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: marker)
                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(AnswerPanelView.render(text))
                    .font(.system(size: 13))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, CGFloat(indent) * 14)
        case let .codeBlock(_, code):
            ScrollView(.horizontal, showsIndicators: false) {
                Text(verbatim: code)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
        case let .quote(text):
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.secondary.opacity(0.45))
                    .frame(width: 3)
                Text(AnswerPanelView.render(text))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .fixedSize(horizontal: false, vertical: true)
        case let .paragraph(text):
            Text(AnswerPanelView.render(text))
                .font(.system(size: 13))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func headingSize(_ level: Int) -> CGFloat {
        switch level {
        case 1: 16
        case 2: 14.5
        default: 13.5
        }
    }
}
