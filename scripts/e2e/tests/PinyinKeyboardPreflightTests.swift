/// Runs the input-method controls without interacting with the desktop.
@main
struct PinyinKeyboardPreflightTests {
    enum Failure: Error { case noWindow, unexpectedProbe }

    @MainActor static func main() async throws {
        for (punctuation, reselected, shifts, sourceAttempts, reason) in [
            ([true], false, 0, 0, "before a language switch"),
            ([false, true], false, 1, 0, "Shift changed"),
            ([false, false], false, 2, 1, "Both Shift states"),
            ([false, false, true], true, 2, 1, "foreground input-source shortcut"),
            ([false, false, false, true], true, 3, 1, "followed by Shift"),
            ([false, false, false, false], true, 4, 1, "Both input-source routes")
        ] {
            var answers = ArraySlice(punctuation)
            var shiftCount = 0
            var selections = 0
            let detail = try await PinyinKeyboardPreflight.prepareLanguage(
                chineseComma: {
                    guard let next = answers.popFirst() else { throw Failure.unexpectedProbe }
                    return next
                },
                toggle: { shiftCount += 1 },
                reselect: { selections += 1; return reselected }
            )
            precondition(answers.isEmpty && shiftCount == shifts && selections == sourceAttempts && detail.contains(reason))
        }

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
