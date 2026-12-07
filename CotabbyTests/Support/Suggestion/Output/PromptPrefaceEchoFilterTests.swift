import XCTest
@testable import Cotabby

/// `PromptPrefaceEchoFilter` cuts a completion where it starts writing Cotabby's own prompt
/// preface, and its phrase list must stay the renderer's real wording.
final class PromptPrefaceEchoFilterTests: XCTestCase {
    func testMeasuredEchoKeepsOnlyTheTextBeforeIt() {
        // Measured in ChatGPT with the Open Source engine.
        XCTAssertEqual(PromptPrefaceEchoFilter.truncated("4 5.6 Sol\nThe user usually writes in"), "4 5.6 Sol")
        XCTAssertEqual(PromptPrefaceEchoFilter.truncated(" the agenda. Context on screen: Inbox"), " the agenda.")
        XCTAssertEqual(PromptPrefaceEchoFilter.truncated(" sounds good. Human: and then"), " sounds good.")
        XCTAssertEqual(PromptPrefaceEchoFilter.truncated(" works. Assistant: Sure"), " works.")
        // Measured in the model eval: the reply turn after the writer's "Human: " cue.
        XCTAssertEqual(PromptPrefaceEchoFilter.truncated(". I will try to get back to you soon.\nAI: No problem."), ". I will try to get back to you soon.")
        XCTAssertEqual(PromptPrefaceEchoFilter.truncated(" the AI: a summary"), " the AI: a summary")
        XCTAssertEqual(PromptPrefaceEchoFilter.truncated("Notes the writer keeps in mind: Imperum"), "")
    }

    func testLineStartPhrasesOnlyCountAtTheStartOfALine() {
        XCTAssertEqual(PromptPrefaceEchoFilter.truncated(" a book written by her"), " a book written by her")
        XCTAssertEqual(PromptPrefaceEchoFilter.truncated(" thanks,\nWritten by Senad."), " thanks,")
    }

    func testOrdinaryCompletionsAreUnchanged() {
        for text in [" proposal we discussed last week.", " meeting\nnext line", ""] {
            XCTAssertEqual(PromptPrefaceEchoFilter.truncated(text), text)
        }
    }

    func testEveryPhraseIsWordingTheRendererActuallyWrites() {
        let prompts = Self.surfaceClasses.map(Self.fullPrompt)
        for phrase in PromptPrefaceEchoFilter.anywherePhrases + PromptPrefaceEchoFilter.lineStartPhrases {
            XCTAssertTrue(prompts.contains { $0.contains(phrase) }, "not in the prompt any more: \(phrase)")
        }
    }

    /// The reverse of the wording check: every line of Cotabby's own preface, echoed on its own or
    /// after a real start, must be cut. Renders the preface with every optional section on, once
    /// per writing surface that gets a surface line, so a renderer wording change or a new section
    /// fails here instead of reaching the ghost text. Lines opening with a curly quote are the
    /// user's own text (history examples, the following passage), not preface wording.
    func testEveryRenderedPrefaceLineIsCut() {
        for surfaceClass in Self.surfaceClasses {
            let prompt = Self.fullPrompt(surfaceClass: surfaceClass)
            let caretTail = "\n\n" + BaseCompletionPromptRenderer.draftTurnCue + Self.prefix
            XCTAssertTrue(prompt.hasSuffix(caretTail))
            let preface = prompt.dropLast(caretTail.count)
            // The screen excerpt's own rows are screen text, not preface wording.
            let lines = preface.split(separator: "\n").map(String.init).filter { !$0.hasPrefix("“") && $0 != "screen text" }
            // Every optional section rendered: surface, persona, language, notes, history heading,
            // screen, following heading.
            XCTAssertEqual(lines.count, 7, "\(surfaceClass): \(lines)")
            for line in lines {
                XCTAssertEqual(PromptPrefaceEchoFilter.truncated(line), "", "\(surfaceClass) echo not cut: \(line)")
                XCTAssertEqual(
                    PromptPrefaceEchoFilter.truncated("4 5.6 Sol\n" + line), "4 5.6 Sol",
                    "\(surfaceClass) echo after a real start not cut: \(line)"
                )
            }
        }
    }

    func testSurfaceFormatWordOnlyCountsInItsRenderedForm() {
        for text in [" the format: email is fine", "\nFormat: PDF, two pages", " App: Mail"] {
            XCTAssertEqual(PromptPrefaceEchoFilter.truncated(text), text)
        }
        XCTAssertEqual(PromptPrefaceEchoFilter.truncated(" soon.\nFormat: chat; App: Slack."), " soon.")
        XCTAssertEqual(PromptPrefaceEchoFilter.truncated("Earlier writing by the same author:\n“Hi”"), "")
    }

    private static let prefix = "Best regards,\n"

    /// Every class that gets a surface line; code editors and terminals get none.
    private static let surfaceClasses: [AppSurfaceClass] = [.email, .chat, .browser, .other]

    private static func fullPrompt(surfaceClass: AppSurfaceClass) -> String {
        BaseCompletionPromptRenderer.prompt(
            prefixText: prefix,
            userName: "Senad",
            trailingText: "rest of the passage",
            extendedContext: "Imperum builds a SOC platform.",
            languageInstruction: LanguageCatalog.promptInstruction(for: ["en", "tr"]),
            visualContextSummary: "screen text",
            surfaceContext: SurfaceContext(
                surfaceClass: surfaceClass, applicationName: "Mail", windowTitle: "Re: Q3",
                domain: "mail.example.com", fieldPlaceholder: "Message"
            ),
            historyExamples: ["See you at the offsite."]
        )
    }
}
