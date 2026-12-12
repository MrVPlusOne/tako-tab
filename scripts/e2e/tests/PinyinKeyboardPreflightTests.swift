/// Runs the input-method controls without interacting with the desktop.
@main
struct PinyinKeyboardPreflightTests {
    enum Failure: Error { case noWindow, unexpectedProbe }

    @MainActor static func main() async throws {
        for (punctuation, shifts, reason) in [
            ([true], 0, "before a language switch"),
            ([false, true], 1, "Shift changed"),
            ([false, false], 2, "Both Shift states")
        ] {
            var answers = ArraySlice(punctuation)
            var shiftCount = 0
            let detail = try await PinyinKeyboardPreflight.prepareLanguage(
                chineseComma: {
                    guard let next = answers.popFirst() else { throw Failure.unexpectedProbe }
                    return next
                },
                toggle: { shiftCount += 1 }
            )
            precondition(answers.isEmpty && shiftCount == shifts && detail.contains(reason))
        }

        let browser = "org.example.browser"
        let webApp = browser + ".app.scratch"
        func permits(_ front: String?, pinned: Bool = true) -> Bool {
            PinyinKeyboardPreflight.permitsFrontmost(front, browser: browser, webApp: webApp, hasScratchURL: pinned)
        }
        precondition(permits(browser) && permits(webApp))
        precondition(!permits(webApp, pinned: false) && !permits(browser + ".app.another") && !permits(nil))

        var source = PinyinKeyboardPreflight.SourceConfirmation(id: "original")
        precondition(!source.observe("original", at: 0))
        precondition(!source.observe("other", at: 0.2))
        precondition(!source.observe("original", at: 0.4))
        precondition(!source.observe(nil, at: 0.6))
        precondition(!source.observe("original", at: 0.9))
        precondition(!source.observe("original", at: 1.1))
        precondition(source.observe("original", at: 1.3))

        for opens in [true, false] {
            var posted = ""
            var confirmations = 0
            do {
                try await PinyinKeyboardPreflight.enterSpelling("haha", press: { key, index in
                    posted.append(key)
                    precondition(index == posted.count)
                }, confirm: { pair in
                    confirmations += 1
                    precondition(posted == "ha" && pair == posted)
                    if !opens { throw Failure.noWindow }
                })
                precondition(opens && posted == "haha")
            } catch Failure.noWindow {
                precondition(!opens && posted == "ha")
            }
            precondition(confirmations == 1)
        }
        print("Pinyin driver language and two-key checks passed.")
    }
}
