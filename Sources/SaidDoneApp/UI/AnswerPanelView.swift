import SwiftUI

/// The Ask Anything answer. Floats over the user's app without taking focus, so Insert pastes where they were.
struct AnswerPanelView: View {
    let panel: AnswerPanel

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var retainedAnswer: AnswerPanel.Answer?

    private var activeAnswer: AnswerPanel.Answer? { panel.current ?? retainedAnswer }
    private var isShowing: Bool { panel.current != nil }

    var body: some View {
        Group {
            if let answer = activeAnswer {
                card(for: answer)
                    .scaleEffect(isShowing || reduceMotion ? 1.0 : 0.97)
                    .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.84), value: isShowing)
            }
        }
        .onAppear {
            if let current = panel.current { retainedAnswer = current }
        }
        .onChange(of: panel.current) { _, newValue in
            if let newValue { retainedAnswer = newValue }
        }
        .task(id: isShowing) {
            if isShowing {
                if let current = panel.current { retainedAnswer = current }
                return
            }
            // Hold the last card while FloatingPanel finishes its 0.14s fade-out.
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled, !isShowing else { return }
            retainedAnswer = nil
        }
    }

    private func card(for answer: AnswerPanel.Answer) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.purple.opacity(colorScheme == .dark ? 0.22 : 0.11))
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.purple.opacity(colorScheme == .dark ? 0.34 : 0.18), lineWidth: 0.7)
                    Image(systemName: "sparkles")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(
                            LinearGradient(
                                colors: [
                                    Color(red: 0.60, green: 0.36, blue: 0.97),
                                    Color(red: 0.75, green: 0.44, blue: 0.99),
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                }
                .frame(width: 24, height: 24)

                Text(verbatim: answer.question)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)

                Spacer(minLength: 8)

                AnswerCloseButton(action: panel.close)
                    .help(tr("Close (Esc)"))
                    .accessibilityLabel(tr("Close"))
            }

            Rectangle()
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.07))
                .frame(height: 0.5)

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(Self.parseBlocks(answer.text).enumerated()), id: \.offset) { _, block in
                                MarkdownBlockView(block: block)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Color.clear
                            .frame(height: 0)
                            .id("answer-bottom")
                    }
                }
                .frame(maxHeight: 360)
                .fixedSize(horizontal: false, vertical: true)
                .onChange(of: answer.text) { _, _ in
                    guard answer.isStreaming else { return }
                    proxy.scrollTo("answer-bottom", anchor: .bottom)
                }
            }

            HStack(spacing: 8) {
                if answer.isStreaming {
                    StreamingAnswerIndicator()
                }
                Spacer()
                Button(action: panel.copy) {
                    HStack(spacing: 5) {
                        Image(systemName: panel.copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(panel.copied ? Color.green : Color.secondary)
                            .contentTransition(.symbolEffect(.replace))
                        Text(panel.copied ? tr("Copied") : tr("Copy"))
                            .contentTransition(.opacity)
                    }
                }
                .buttonStyle(AnswerActionButtonStyle(prominent: false, highlighted: panel.copied))
                .disabled(answer.isStreaming)
                .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.78), value: panel.copied)

                Button(action: { panel.insert() }) {
                    Text(tr("Insert"))
                }
                .buttonStyle(AnswerActionButtonStyle(prominent: true))
                .disabled(answer.isStreaming)
            }
            .padding(.top, 2)
        }
        .padding(16)
        .frame(width: 480)
        .background(.regularMaterial, in: shape)
        .overlay {
            shape.strokeBorder(
                LinearGradient(
                    colors: colorScheme == .dark
                        ? [.white.opacity(0.22), .white.opacity(0.08), .white.opacity(0.05)]
                        : [.white.opacity(0.80), .black.opacity(0.05), .black.opacity(0.11)],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 0.8
            )
            .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.36 : 0.14), radius: 18, y: 8)
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.20 : 0.06), radius: 3, y: 1)
        .padding(20)
    }

    enum MarkdownBlock: Equatable {
        case heading(level: Int, text: String)
        case bullet(indent: Int, text: String)
        case numbered(indent: Int, marker: String, text: String)
        case codeBlock(language: String?, code: String)
        case quote(String)
        case paragraph(String)
    }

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
                    .lineSpacing(2.5)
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
                    .lineSpacing(2.5)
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
                .lineSpacing(2.5)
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

private struct AnswerCloseButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 10.5, weight: .semibold))
        }
        .buttonStyle(AnswerCloseButtonStyle())
    }
}

private struct AnswerCloseButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isHovering ? Color.primary : Color.secondary)
            .frame(width: 24, height: 24)
            .background(
                Circle().fill(Color.primary.opacity(configuration.isPressed ? 0.14 : (isHovering ? 0.08 : 0.0)))
            )
            .contentShape(Circle())
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.90 : 1.0)
            .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.74), value: configuration.isPressed)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isHovering)
            .onHover { isHovering = $0 }
    }
}

private struct StreamingAnswerIndicator: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(
                    colorScheme == .dark
                        ? Color(red: 0.75, green: 0.44, blue: 0.99)
                        : Color(red: 0.60, green: 0.36, blue: 0.97)
                )
                .frame(width: 6, height: 6)
                .opacity(reduceMotion ? 0.85 : (pulsing ? 0.35 : 0.95))
            Text(tr("Answering…"))
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) {
                pulsing = true
            }
        }
    }
}

private struct AnswerActionButtonStyle: ButtonStyle {
    let prominent: Bool
    var highlighted = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let activeHover = isEnabled && isHovering
        let activePress = isEnabled && configuration.isPressed
        configuration.label
            .font(.system(size: 12, weight: prominent ? .semibold : .medium))
            .foregroundStyle(prominent ? Color.white : (highlighted ? Color.green : Color.primary))
            .padding(.horizontal, 12)
            .frame(height: 26)
            .background {
                if prominent {
                    shape.fill(Color.accentColor.opacity(activePress ? 0.82 : (activeHover ? 0.94 : 1.0)))
                } else if highlighted {
                    shape.fill(Color.green.opacity(colorScheme == .dark ? 0.18 : 0.12))
                } else {
                    let base = colorScheme == .dark ? 0.10 : 0.06
                    let hover = colorScheme == .dark ? 0.16 : 0.10
                    shape.fill(Color.primary.opacity(activePress ? hover + 0.04 : (activeHover ? hover : base)))
                }
            }
            .overlay {
                shape.strokeBorder(
                    prominent
                        ? Color.white.opacity(0.22)
                        : (highlighted ? Color.green.opacity(0.32) : Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.10)),
                    lineWidth: 0.7
                )
            }
            .opacity(isEnabled ? 1.0 : 0.45)
            .contentShape(shape)
            .scaleEffect(activePress && !reduceMotion ? 0.95 : 1.0)
            .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.74), value: activePress)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: activeHover)
            .onHover { isHovering = $0 }
    }
}
