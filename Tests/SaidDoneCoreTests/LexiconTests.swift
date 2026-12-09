import Foundation
import Testing
@testable import SaidDoneCore

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

struct LexiconTests {
    private func lexicon(_ terms: [(String, [String])]) -> Lexicon {
        var lexicon = Lexicon()
        for (text, misheard) in terms { lexicon.add(text, misheard: misheard, at: t0) }
        return lexicon
    }

    @Test func replacesWholeASCIIWordsCaseInsensitively() {
        let lexicon = lexicon([("Claude", ["clod"])])
        #expect(lexicon.correct("i asked clod and Clod") == "i asked Claude and Claude")
        #expect(lexicon.correct("clodhopper") == "clodhopper")
    }

    @Test func cjkMatchesAsSubstring() {
        #expect(lexicon([("Simon", ["塞门"])]).correct("我叫塞门") == "我叫Simon")
    }

    @Test func longestVariantWinsAndReplacementsAreNotReplacedAgain() {
        let lexicon = lexicon([("VS Code", ["vs code"]), ("Coder", ["code"])])
        #expect(lexicon.correct("open vs code, then code") == "open VS Code, then Coder")
    }

    @Test func regexCharactersAreLiteral() {
        #expect(lexicon([("C++", ["c plus plus"])]).correct("i write c plus plus") == "i write C++")
        #expect(lexicon([("Objective-C", ["objc++"])]).correct("objc++ code") == "Objective-C code")
    }

    @Test func casingIsFixedOnlyForCaseSensitiveTerms() {
        let lexicon = lexicon([("GitHub", []), ("JSON", []), ("Apple", []), ("US", [])])
        #expect(lexicon.correct("push to github as json") == "push to GitHub as JSON")
        #expect(lexicon.correct("an apple for us") == "an apple for us")
    }

    @Test func learnedMishearingsAreHintsNotReplacements() {
        var lexicon = Lexicon()
        lexicon.learn([Correction(heard: "Verso", meant: "Vercel")], at: t0)
        #expect(lexicon.correct("deploy on Verso") == "deploy on Verso")
        #expect(lexicon.recognitionHints() == ["Vercel"])
        #expect(lexicon.terms.first?.origin == .learned)
    }

    @Test func learningIsIdempotentAndNeverHijacksAnotherTerm() {
        var lexicon = lexicon([("Swift", [])])
        #expect(lexicon.learn([Correction(heard: "Swift", meant: "SwiftUI")], at: t0).isEmpty)
        let first = lexicon.learn([Correction(heard: "Verso", meant: "Vercel")], at: t0)
        let again = lexicon.learn([Correction(heard: "Verso", meant: "Vercel")], at: t0)
        #expect(first.map(\.text) == ["Vercel"])
        #expect(again.isEmpty)
        #expect(lexicon.terms.count == 2)
    }

    @Test func addingALearnedSpellingMakesItManual() {
        var lexicon = Lexicon()
        lexicon.learn([Correction(heard: "Verso", meant: "Vercel")], at: t0)
        lexicon.add("vercel", misheard: ["vessel"], at: t0)
        #expect(lexicon.terms.count == 1)
        #expect(lexicon.terms[0].origin == .manual)
        #expect(lexicon.terms[0].misheard == ["Verso", "vessel"])
        #expect(lexicon.correct("on Verso") == "on vercel")
    }

    @Test func hintsListManualTermsFirstNewestFirst() {
        var lexicon = Lexicon()
        lexicon.add("Old", at: t0)
        lexicon.add("New", at: t0.addingTimeInterval(10))
        lexicon.learn([Correction(heard: "Verso", meant: "Vercel")], at: t0.addingTimeInterval(20))
        #expect(lexicon.recognitionHints() == ["New", "Old", "Vercel"])
        #expect(lexicon.recognitionHints(limit: 1) == ["New"])
    }

    @Test func recognitionPromptIsASentenceInTheSpokenLanguage() {
        func prompt(_ language: Language?, _ terms: [String]) -> String? {
            RecognitionHints(language: language, vocabulary: terms).prompt
        }
        #expect(prompt(.chinese, ["API", "bug", "Vercel"]) == "我们刚才聊到了 API、bug 和 Vercel。")
        #expect(prompt(.chinese, ["API"]) == "我们刚才聊到了 API。")
        #expect(prompt(.chinese, []) == "以下是普通话的句子。")
        #expect(prompt(.english, ["API", "bug"]) == "We just talked about API and bug.")
        #expect(prompt(.english, [""]) == nil)
        #expect(prompt("ja", ["API", "bug"]) == "先ほど API と bug について話しました。")
        #expect(prompt("pt", ["API", "bug"]) == "We just talked about API and bug.")
        #expect(prompt(nil, ["API", "bug"]) == "We just talked about API and bug.")
        #expect(prompt(nil, []) == nil)
    }

    @Test func recognitionPromptCapsLengthPreservingTopPriorityTerms() throws {
        let manyChinese = (1...80).map { "专有名词编号\($0)" }
        let zhPrompt = try #require(RecognitionHints(language: .chinese, vocabulary: manyChinese).prompt)
        #expect(zhPrompt.count <= 200)
        #expect(zhPrompt.utf8.count <= 360)
        #expect(zhPrompt.contains("专有名词编号1"))
        #expect(!zhPrompt.contains("专有名词编号80"))

        let manyEnglish = (1...80).map { "ServiceName\($0)" }
        let enPrompt = try #require(RecognitionHints(language: .english, vocabulary: manyEnglish).prompt)
        #expect(enPrompt.count <= 200)
        #expect(enPrompt.contains("ServiceName1"))
        #expect(!enPrompt.contains("ServiceName80"))
    }

    @Test func largeLexiconCorrectsAccuratelyWithoutCaptureGroupScan() {
        var entries: [(String, [String])] = (0..<200).map { ("Term\($0)", ["misheard\($0)"]) }
        entries.append(("VS Code", ["vs code"]))
        entries.append(("Coder", ["code"]))
        entries.append(("飞书", ["非舒"]))
        let lex = lexicon(entries)
        #expect(lex.correct("open vs code with misheard0, MISHEARD199 and 非舒") == "open VS Code with Term0, Term199 and 飞书")
    }

    @Test func editingRespellsAndMergesIntoAnExistingSpelling() throws {
        var lexicon = lexicon([("Vercel", ["Verso"]), ("Swift", [])])
        lexicon.learn([Correction(heard: "Sweeft", meant: "SwiftUI")], at: t0)
        let learned = try #require(lexicon.terms.first { $0.text == "SwiftUI" })
        let respelled = lexicon.edit(learned.id, text: " SwiftUI ", misheard: ["swift ui", ""])
        #expect(respelled)
        let edited = try #require(lexicon.terms.first { $0.id == learned.id })
        #expect(edited.origin == .manual)
        #expect(edited.misheard == ["swift ui"])

        let swift = try #require(lexicon.terms.first { $0.text == "Swift" })
        let merged = lexicon.edit(swift.id, text: "vercel", misheard: ["vessel"])
        #expect(merged)
        #expect(lexicon.terms.map(\.text) == ["Vercel", "SwiftUI"])
        #expect(lexicon.terms[0].misheard == ["Verso", "vessel"])
        let emptied = lexicon.edit(edited.id, text: " , ", misheard: [])
        #expect(!emptied)
    }

    @Test func csvRoundTripsAndMerges() {
        var lexicon = Lexicon()
        #expect(lexicon.importCSV("Vercel,Verso|vessel\n\nSaidDone\n张三,章三\n", at: t0) == 3)
        let csv = lexicon.exportCSV()
        #expect(csv == "Vercel,Verso|vessel\nSaidDone\n张三,章三\n")
        var copy = Lexicon()
        copy.importCSV(csv, at: t0)
        copy.importCSV("vercel,versal", at: t0)
        #expect(copy.terms.map(\.text) == ["vercel", "SaidDone", "张三"])
        #expect(copy.terms[0].misheard == ["Verso", "vessel", "versal"])
    }

    @Test func termsCannotHoldSeparators() {
        #expect(Term.clean("  a,b|c\n ") == "a b c")
        #expect(Term.clean(" , ") == nil)
    }

    @Test func correctionsAreTermLikeOneToOneSwaps() {
        #expect(Lexicon.corrections(inserted: "deploy on Verso today", edited: "deploy on Vercel today")
                == [Correction(heard: "Verso", meant: "Vercel")])
        #expect(Lexicon.corrections(inserted: "push to github", edited: "push to GitHub")
                == [Correction(heard: "github", meant: "GitHub")])
        #expect(Lexicon.corrections(inserted: "their car", edited: "there car").isEmpty)
        #expect(Lexicon.corrections(inserted: "a b c", edited: "totally Different Text Now Here Ok More").isEmpty)
        #expect(Lexicon.corrections(inserted: "用 Verso 部署", edited: "用 Vercel 部署")
                == [Correction(heard: "Verso", meant: "Vercel")])
    }

    @Test func cjkCorrectionsDetectSingleSpanProperNounsWithoutFalsePositives() {
        #expect(Lexicon.corrections(inserted: "把文档发到非舒群里", edited: "把文档发到飞书群里")
                == [Correction(heard: "非舒", meant: "飞书")])
        #expect(Lexicon.corrections(inserted: "我们在用同义千文模型", edited: "我们在用通义千问模型")
                == [Correction(heard: "同义千文", meant: "通义千问")])
        #expect(Lexicon.corrections(inserted: "明天找章卫开会", edited: "明天找张伟开会")
                == [Correction(heard: "章卫", meant: "张伟")])
        #expect(Lexicon.corrections(inserted: "在 Mac 上用非舒开会", edited: "在 Mac 上用飞书开会")
                == [Correction(heard: "非舒", meant: "飞书")])
        #expect(Lexicon.corrections(inserted: "用客劳得写代码", edited: "用克洛德写代码")
                == [Correction(heard: "客劳得", meant: "克洛德")])

        #expect(Lexicon.corrections(inserted: "我觉得这个方案可以", edited: "我觉得这个方案不行").isEmpty)
        #expect(Lexicon.corrections(inserted: "明天一起吃火锅吧", edited: "明天一起吃烧烤吧").isEmpty)
        #expect(Lexicon.corrections(inserted: "今天天气很好，去散步", edited: "今天心情不错，去跑步").isEmpty)
        #expect(Lexicon.corrections(inserted: "非舒", edited: "飞书").isEmpty)
        #expect(Lexicon.corrections(inserted: "把这个发给他", edited: "把这个发给她").isEmpty)
        #expect(Lexicon.corrections(inserted: "因为天气不好", edited: "以为天气不好").isEmpty)
        #expect(Lexicon.corrections(inserted: "我用非舒发消息给章卫", edited: "我用飞书发消息给张伟").isEmpty)
    }

    @Test func cachedMatcherInvalidatesOnMutationAndMatchesReferenceRegex() throws {
        var lex = lexicon([
            ("VS Code", ["vs code"]),
            ("Vercel", ["vs", "verso"]),
            ("GitHub", ["get hub"]),
            ("Objective-C", ["objc++"]),
            ("飞书", ["非舒"]),
            ("JSON", []),
        ])
        let inputs = [
            "open vs code and vs codeX and vs, verso on get hub with objc++ and 非舒 in json",
            "GitHub JSON Vercel already clean",
            "vs codevs code myobjc++ code",
            "非舒非舒VS CODE",
            "",
        ]
        for input in inputs {
            let expected = referenceRegexCorrect(lex, input)
            #expect(lex.correct(input) == expected)
            #expect(lex.correct(input) == expected) // cached second hit
        }

        // Mutate lexicon in place: cache must immediately reflect new rules.
        lex.add("SaidDone", misheard: ["said done"], at: t0.addingTimeInterval(5))
        #expect(lex.correct("try said done on vs code") == "try SaidDone on VS Code")
        #expect(lex.recognitionHints().first == "SaidDone")

        // Non-ASCII cased Unicode falls back cleanly to regex strategy.
        let accented = lexicon([("Café", ["café"])])
        #expect(accented.correct("visit CAFÉ today") == "visit Café today")
    }

    private func referenceRegexCorrect(_ lex: Lexicon, _ text: String) -> String {
        var replacements: [String: String] = [:]
        var literals: [String] = []
        for term in lex.terms {
            var sources = term.origin == .manual ? term.misheard : []
            if term.fixesCasing { sources.append(term.text) }
            for source in sources {
                let key = source.lowercased()
                if replacements[key] == nil {
                    replacements[key] = term.text
                    literals.append(source)
                }
            }
        }
        guard !literals.isEmpty else { return text }
        literals.sort { $0.count > $1.count }
        func bounded(_ literal: String) -> String {
            func isWord(_ c: Character?) -> Bool {
                guard let c, c.isASCII else { return false }
                return c.isLetter || c.isNumber || c == "_"
            }
            return (isWord(literal.first) ? "(?<![A-Za-z0-9_])" : "")
                + NSRegularExpression.escapedPattern(for: literal)
                + (isWord(literal.last) ? "(?![A-Za-z0-9_])" : "")
        }
        let pattern = "(?:" + literals.map(bounded).joined(separator: "|") + ")"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return text }
        let source = text as NSString
        var result = ""
        var cursor = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            let matched = source.substring(with: match.range)
            guard let replacement = replacements[matched.lowercased()] else { continue }
            result += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            result += replacement
            cursor = NSMaxRange(match.range)
        }
        return result + source.substring(from: cursor)
    }
}
