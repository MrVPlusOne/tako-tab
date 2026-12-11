import Foundation

/// File overview:
/// The typing scenario and checks of Cotabby's ghost end-to-end test, shared by its two drivers:
/// `GhostTypingEndToEndTests` (in process: the real coordinator and model behind a simulated field,
/// no keyboard or focus needed) and `scripts/e2e/GhostE2E.swift` (real keystrokes into a real window
/// against the installed app). Both hand the scenario a `GhostTypingSurface`; the scenario types,
/// presses Tab, watches every ghost presented, and reports what a person would have seen go wrong:
/// a ghost that settles on one word or none, words that change once shown, a Tab that inserts
/// anything but what was shown, and a buffer that runs dry without a refill.
///
/// Plain Foundation and no Cotabby types, so the keyboard driver compiles it with `swiftc` outside
/// the Xcode project.

/// One presentation of the ghost: the text shown, or nil when it was hidden.
struct GhostPresentation {
    let time: Double
    let text: String?
    /// True when nothing more of the suggestion was coming: the model ended it there.
    var ends = false
    /// True when the next piece of the suggestion did not fit the token limit: the ghost is full.
    var cut = false
}

/// A field someone types into with Cotabby's ghost beside it.
@MainActor
protocol GhostTypingSurface: AnyObject {
    /// Every presentation so far, oldest first. Up to date after `refresh()`.
    var presentations: [GhostPresentation] { get }
    /// The field's text up to the caret, which stays at the end.
    var textBeforeCaret: String { get }
    /// Picks up what happened since the last call (new presentations, the host's own updates).
    func refresh()
    func press(_ character: Character) async throws
    func pressTab() async throws
    /// Types `word` through a Chinese input method: its keys compose it (the host shows it as marked
    /// text) and a last key commits it, Space for a Chinese word (the first candidate) and Return
    /// for English (the letters as typed, the candidate list closing).
    func commit(_ word: String) async throws
}

/// What a run writes: the field's starting text and the sentences typed after it.
struct GhostTypingScript {
    /// What the field holds before the run.
    let prefill: String
    /// Typed one after another, as a person would: up to the `|`, the ghost is checked there
    /// (mid-word or at a word end), then the sentence is finished. Wherever the ghost offers the
    /// sentence's next word it is taken; wherever it offers something else the scenario types its own
    /// next word, so the field always holds these sentences and later suggestions read coherent text.
    let sentences: [String]
    /// What goes between sentences: a space in English, nothing in Chinese.
    let separator: String
    /// Words are typed through an input method (`GhostTypingSurface.commit`). A person cannot type
    /// through a ghost then, since the keys compose letters, so every offer is taken by Tab.
    let usesInputMethod: Bool
    /// The field reports the composition as marked text (as AppKit text views do). Without it the
    /// composing letters look like typed text, and only the keys tell a composition apart.
    var reportsMarkedText = true

    static let english = GhostTypingScript(
        prefill: """
        Notes from Thursday's sync

        We agreed to ship the new onboarding flow next week. Before that, I want to double check the copy \
        on the welcome screen and make sure the analytics events fire correctly.
        """,
        sentences: [
            "Ok let me t|ry to type a few sentences to see how the suggestions feel.",
            "I think we should move the review to next w|eek so the team has more time.",
            "Can you take a look at the| welcome screen copy before Friday?",
            "It might be worth trying a bit diff|erent wording for the main button.",
            "Thanks for the quick rev|iew, I will update the draft tonight.",
            "The main thing I am worried about is| the analytics events on the last step.",
            "Let me know if you have any quest|ions about the plan.",
            "We can also sch|edule a quick call tomorrow to go over the details."
        ],
        separator: " ",
        usesInputMethod: false
    )

    /// The first sentence is the one from the report of a Tab taking several Chinese words at once.
    static let chinese = GhostTypingScript(
        prefill: """
        周四同步会议记录

        我们决定下周上线新的引导流程。在此之前，我想再检查一下欢迎页面的文案，并确认数据埋点都能正常触发。
        """,
        sentences: [
            "我想先看一下这|个模型，然后把这个模型上传到服务器。",
            "我们可以把评审推迟到下|周，这样团队有更多时间准备。",
            "请在周五之前帮我看一下|欢迎页面的文案。",
            "如果你对这个计划有任何问|题，请随时告诉我。"
        ],
        separator: "",
        usesInputMethod: true
    )

    /// Chinese prose with English words in it, typed with the input method on throughout: the English
    /// is committed with Return (a common way of writing mixed text, Dec 5). Its field reports no marked
    /// text, as many hosts don't, so only the keys tell the composition apart.
    static let mixed = GhostTypingScript(
        prefill: """
        周四同步会议记录

        下周我们要上线新的 onboarding 流程，我想先检查一下 welcome screen 的文案。
        """,
        sentences: [
            "我们需要在 review 之前确认所有的 analytics |events 都能正常触发。",
            "这个 feature 的 rollout 计|划我会在明天发给你。",
            "如果 PR 有任何问题，请直接在 Slack 上告|诉我。"
        ],
        separator: "",
        usesInputMethod: true,
        reportsMarkedText: false
    )

    /// Whether an input method composes `word` and commits it: a Chinese or Japanese word, or a word
    /// of letters (English through a Chinese input method). Spaces, digits and punctuation are typed.
    static func isComposed(_ word: String) -> Bool {
        word.contains(where: isSpaceless) || (!word.isEmpty && word.allSatisfy { $0.isLetter && $0.isASCII })
    }

    /// The words of `text` as a reader counts them: whitespace separates words, and a run of Chinese
    /// or Japanese splits into dictionary words (ICU, as `String.enumerateSubstrings` finds them).
    /// Punctuation is not a word.
    static func words(in text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).flatMap { token -> [String] in
            guard token.contains(where: isSpaceless) else {
                return token.contains(where: { $0.isLetter || $0.isNumber }) ? [String(token)] : []
            }
            var words: [String] = []
            token.enumerateSubstrings(in: token.startIndex..<token.endIndex, options: .byWords) { word, _, _, _ in
                if let word { words.append(word) }
            }
            return words
        }
    }

    /// The pieces an input method commits for `text`: each word, and each run of punctuation or
    /// spaces between words on its own.
    static func inputMethodPieces(of text: String) -> [String] {
        var pieces: [String] = []
        var cursor = text.startIndex
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: .byWords) { _, range, _, _ in
            if cursor < range.lowerBound { pieces.append(String(text[cursor..<range.lowerBound])) }
            pieces.append(String(text[range]))
            cursor = range.upperBound
        }
        if cursor < text.endIndex { pieces.append(String(text[cursor...])) }
        return pieces
    }

    /// Han ideographs, Hiragana and Katakana: the scripts written without spaces between words.
    static func isSpaceless(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        return scalar.properties.isIdeographic || (0x3040...0x30FF).contains(scalar.value)
    }
}

/// Everything a run observed, and the failures found in it.
struct GhostTypingReport: Encodable {
    struct Checkpoint: Encodable {
        let label: String
        let textBeforeCaret: String
        let ghost: String?
        /// The model ended the suggestion there; a short ghost is then its whole answer.
        let ghostEnds: Bool
        /// The next piece did not fit the token limit; a short ghost is then as long as it may be.
        let ghostCut: Bool
        /// From the last key to the first ghost shown after it.
        let firstGhostMilliseconds: Double?
    }

    struct Step: Encodable {
        let kind: String
        let shownBefore: String?
        let input: String
        let shownAfter: String?
    }

    /// Independent host controls, when a keyboard scenario needs them to interpret an insertion.
    var controls: [String]?
    var checkpoints: [Checkpoint] = []
    var steps: [Step] = []
    var failures: [String] = []
    /// One-word ghosts the token limit cut short because the next piece was too long: allowed, but
    /// listed so a reader sees how often the limit leaves a single word.
    var cutShort: [String] = []
    var aborted: String?
    var passed = false

    /// A short human-readable account: every check, then the failures.
    var summary: String {
        var lines = checkpoints.map { checkpoint in
            let latency = checkpoint.firstGhostMilliseconds.map { String(format: "%5.0f ms", $0) } ?? "        "
            return "\(checkpoint.label.padding(toLength: 26, withPad: " ", startingAt: 0)) \(latency)  "
                + "…\(checkpoint.textBeforeCaret.suffix(30).debugDescription) -> \(checkpoint.ghost?.debugDescription ?? "nil")"
                + (checkpoint.ghostEnds ? " (ends)" : "")
        }
        let tabs = steps.filter { $0.kind == "tab" }.count
        lines.append("\(checkpoints.count) checks, \(steps.count - tabs) typed-through keys, \(tabs) Tabs")
        lines += controls ?? []
        if let aborted { lines.append("ABORTED: \(aborted)") }
        lines += cutShort.map { "LIMIT: \($0)" }
        lines += failures.map { "FAIL: \($0)" }
        lines.append(passed ? "PASSED" : "FAILED")
        return lines.joined(separator: "\n")
    }
}

/// Types the scenario into a surface and checks what the ghost shows.
@MainActor
final class GhostTypingScenario {
    private let surface: GhostTypingSurface
    private let script: GhostTypingScript
    private let sentences: [String]
    private let typingInterval: Double
    /// Scales every wait (settling, timeouts) for a surface whose model answers faster than a real
    /// one; 1 for real models.
    private let timeScale: Double
    /// How long after the last key the app shows more than the next word ("Only show the next word
    /// while typing fast", `SuggestionCoordinator.typingPauseBeforeFollowingWords`); 0 when it does
    /// not hold words back. A checkpoint reads the ghost only after it, as a person who pauses sees it.
    private let fullGhostDelay: Double
    private var report = GhostTypingReport()
    private var lastKeyTime = 0.0

    init(
        surface: GhostTypingSurface, script: GhostTypingScript = .english, phraseLimit: Int? = nil,
        typingInterval: Double = 0.09, timeScale: Double = 1, fullGhostDelay: Double = 0
    ) {
        self.surface = surface
        self.script = script
        sentences = Array(script.sentences.prefix(phraseLimit ?? script.sentences.count))
        self.typingInterval = typingInterval
        self.timeScale = timeScale
        self.fullGhostDelay = fullGhostDelay
    }

    func run() async -> GhostTypingReport {
        do {
            for (index, sentence) in sentences.enumerated() {
                try await write(sentence, index: index)
            }
        } catch {
            report.aborted = "\(error)"
        }
        evaluate()
        return report
    }

    private var current: String? { surface.presentations.last?.text }

    // MARK: Scenario

    private func write(_ sentence: String, index: Int) async throws {
        let parts = sentence.split(separator: "|", maxSplits: 1).map(String.init)
        let target = script.separator + parts.joined()
        let start = surface.textBeforeCaret.count
        try await type(script.separator + parts[0])
        // The model may still be loading for the first sentence; nothing is checked before then.
        if index == 0, await waitForGhost(timeout: 90) == nil { throw GhostTypingScenarioError.noGhost }
        await checkpoint("sentence \(index + 1)")

        var takesByTab = true
        var emptyTabs = 0
        while true {
            let written = String(surface.textBeforeCaret.dropFirst(start))
            guard target.hasPrefix(written) else {
                report.failures.append("The field left the sentence: \"…\(written.suffix(30))\" is not part of \"\(target)\"")
                return
            }
            let rest = String(target.dropFirst(written.count))
            guard !rest.isEmpty else { return }
            let offered = Self.firstUnit(of: await settle(quiet: 0.3, timeout: 1.5) ?? "")
            // A Tab that keeps inserting nothing would be pressed forever; after three the scenario
            // types the word itself (each was already reported).
            if !offered.trimmingCharacters(in: .whitespaces).isEmpty, rest.hasPrefix(offered), emptyTabs < 3 {
                let before = surface.textBeforeCaret
                if takesByTab || script.usesInputMethod { try await acceptWithTab() } else { try await typeThrough(offered) }
                emptyTabs = surface.textBeforeCaret == before ? emptyTabs + 1 : 0
                takesByTab.toggle()
            } else {
                emptyTabs = 0
                let word = Self.firstUnit(of: rest)
                try await type(word)
                await checkpoint("sentence \(index + 1), typed \"\(word.trimmingCharacters(in: .whitespaces))\"")
            }
        }
    }

    /// The first word of `text` as Tab takes it: what leads it (spaces, punctuation the user's word
    /// left behind), the word, then the punctuation and spaces that end it. A Chinese or Japanese
    /// word ends where ICU ends it; others at the next space.
    static func firstUnit(of text: String) -> String {
        let lead = text.prefix { !$0.isLetter && !$0.isNumber }
        let rest = text.dropFirst(lead.count)
        var word: Substring
        if let first = rest.first, GhostTypingScript.isSpaceless(first) {
            var end = rest.endIndex
            rest.enumerateSubstrings(in: rest.startIndex..<rest.endIndex, options: .byWords) { _, range, _, stop in
                end = range.upperBound
                stop = true
            }
            word = rest[..<rest[end...].prefix { !$0.isLetter && !$0.isNumber && !$0.isWhitespace
                && !GhostTypingScript.isSpaceless($0) && !"([{\"'「『（【《".contains($0) }.endIndex]
        } else {
            word = rest.prefix { !$0.isWhitespace }
        }
        let trailing = rest[word.endIndex...].prefix { $0.isWhitespace && !$0.isNewline }
        return String(lead + word + trailing)
    }

    /// Reads the ghost once it has stopped changing and records it. While it settles after the last
    /// key the ghost may only grow: streamed words, the final result and refills each add to the
    /// end, and a word once shown never changes.
    private func checkpoint(_ label: String) async {
        let lastKey = lastKeyTime
        if fullGhostDelay > 0 { await pause(max(0, lastKey + fullGhostDelay + 0.05 - now())) }
        let ghost = await settle()
        let shownSince = surface.presentations.filter { $0.time >= lastKey }.compactMap(\.text)
        // A presentation for the state before the last key can land after it; the next one then
        // starts past the letters that key typed, which is the ghost advancing, not changing.
        let typed = surface.textBeforeCaret
        func grows(_ earlier: String, _ later: String) -> Bool {
            (0...earlier.count).contains { consumed in
                typed.hasSuffix(earlier.prefix(consumed)) && later.hasPrefix(earlier.dropFirst(consumed))
            }
        }
        for (earlier, later) in zip(shownSince, shownSince.dropFirst()) where !grows(earlier, later) {
            report.failures.append("While settling at \(label), the ghost changed from \"\(earlier)\" to \"\(later)\"")
            break
        }
        let firstGhost = surface.presentations.first { $0.time >= lastKey && $0.text != nil }
        report.checkpoints.append(.init(
            label: label,
            textBeforeCaret: String(surface.textBeforeCaret.suffix(60)),
            ghost: ghost,
            ghostEnds: surface.presentations.last?.ends ?? false,
            ghostCut: surface.presentations.last?.cut ?? false,
            firstGhostMilliseconds: firstGhost.map { ($0.time - lastKey) * 1000 }
        ))
    }

    /// Types `text`, which the ghost shows next, one key at a time, and checks after each that the
    /// ghost still shows the rest of what it showed.
    private func typeThrough(_ text: String) async throws {
        for character in text {
            surface.refresh()
            guard let before = current, before.first == character else {
                try await press(character)
                await pause(typingInterval)
                continue
            }
            let count = surface.presentations.count
            try await press(character)
            await settleAfterKey(since: count)
            let after = current
            let rest = String(before.dropFirst())
            report.steps.append(.init(kind: "type", shownBefore: before, input: String(character), shownAfter: after))
            if !rest.isEmpty, surface.presentations[count...].contains(where: { $0.text == nil }) {
                report.failures.append("Typing through \"\(character)\" hid the ghost \"\(before)\" for a moment")
            }
            // While the app holds a ghost to its next word as the user types, the rest may be cut to
            // that word (it comes back after the pause), but never changed.
            let kept = fullGhostDelay > 0
                ? !(after ?? "").isEmpty && rest.hasPrefix(after ?? "") && GhostTypingScript.words(in: after ?? "").count <= 1
                    || (after ?? "").hasPrefix(rest)
                : (after ?? "").hasPrefix(rest)
            if !rest.isEmpty, !kept {
                report.failures.append("Typing through \"\(character)\" changed the ghost from \"\(before)\" to \"\(after ?? "<hidden>")\"")
            }
            await pause(typingInterval)
        }
    }

    /// Presses Tab and checks it inserted what the ghost showed, kept the rest of the ghost as it
    /// was, and that an emptied ghost is refilled.
    private func acceptWithTab() async throws {
        // A person presses Tab only when something is shown; with nothing shown the field would take
        // a real Tab.
        guard let before = await waitForGhost(timeout: 1) else {
            report.failures.append("No ghost to accept after \"…\(surface.textBeforeCaret.suffix(30))\"")
            return
        }
        let fieldBefore = surface.textBeforeCaret
        let endsThere = surface.presentations.last?.ends ?? false
        let count = surface.presentations.count
        try await surface.pressTab()
        lastKeyTime = now()
        await settleAfterKey(since: count)
        let inserted = surface.textBeforeCaret.hasPrefix(fieldBefore)
            ? String(surface.textBeforeCaret.dropFirst(fieldBefore.count)) : "<field rewritten>"
        var after = current
        let rest = String(before.dropFirst(inserted.count))
        if rest.isEmpty, after == nil, !endsThere {
            // Tab took everything shown, and more was coming: the refill should bring it shortly.
            after = await waitForGhost(timeout: 1.5)
            if after == nil { report.failures.append("No refill after Tab took the last shown words \"\(before)\"") }
        }
        report.steps.append(.init(kind: "tab", shownBefore: before, input: inserted, shownAfter: after))
        if inserted.contains("\t") {
            report.failures.append("Tab went to the field instead of accepting \"\(before)\"")
        } else if inserted.isEmpty {
            report.failures.append("Tab inserted nothing while the ghost showed \"\(before)\"")
        } else if !before.hasPrefix(inserted) {
            report.failures.append("Tab inserted \"\(inserted)\" but the ghost showed \"\(before)\"")
        } else if GhostTypingScript.words(in: inserted).count > 1 {
            report.failures.append("One Tab inserted several words \"\(inserted)\"")
        } else if !rest.isEmpty, !(after ?? "").hasPrefix(rest) {
            report.failures.append("Tab changed the ghost from \"\(before)\" to \"\(after ?? "<hidden>")\"")
        }
    }

    /// A settled ghost must exist and show more than one word, unless the model ended the suggestion
    /// after that word (`GhostPresentation.ends`). A one-word ghost whose next piece does not fit the
    /// token limit (`GhostPresentation.cut`) is as long as the window allows: listed, not failed.
    private func evaluate() {
        for checkpoint in report.checkpoints {
            let at = "\(checkpoint.label), after \"…\(checkpoint.textBeforeCaret.suffix(30))\""
            guard let ghost = checkpoint.ghost else {
                report.failures.append("No ghost at \(at)")
                continue
            }
            guard GhostTypingScript.words(in: ghost).count <= 1, !checkpoint.ghostEnds else { continue }
            if checkpoint.ghostCut {
                report.cutShort.append("One-word ghost \"\(ghost)\" at \(at): the next piece does not fit the limit")
            } else {
                report.failures.append("One-word ghost \"\(ghost)\" at \(at)")
            }
        }
        report.passed = report.aborted == nil && report.failures.isEmpty
    }

    // MARK: Waiting on the ghost

    /// Waits until the ghost has not changed for `quiet` seconds while showing text, or `timeout`
    /// seconds pass.
    private func settle(quiet: Double = 0.6, timeout: Double = 3) async -> String? {
        let quiet = quiet * timeScale, timeout = timeout * timeScale
        let start = now()
        var seen = -1
        var changedAt = start
        while true {
            surface.refresh()
            if surface.presentations.count != seen {
                seen = surface.presentations.count
                changedAt = now()
            }
            if current != nil, now() - changedAt >= quiet { return current }
            if now() - start >= timeout { return current }
            await pause(0.02)
        }
    }

    /// After a key: waits for the first reaction, then until it has been quiet for 0.15 s.
    private func settleAfterKey(since count: Int) async {
        let start = now()
        var seen = count
        var changedAt = start
        while now() - start < timeScale {
            surface.refresh()
            if surface.presentations.count != seen {
                seen = surface.presentations.count
                changedAt = now()
            }
            if seen > count, now() - changedAt >= 0.15 * timeScale { return }
            await pause(0.02)
        }
    }

    private func waitForGhost(timeout: Double) async -> String? {
        let deadline = now() + timeout * max(timeScale, 0.2)
        while now() < deadline {
            surface.refresh()
            if let current { return current }
            await pause(0.02)
        }
        return nil
    }

    // MARK: Keys

    private func type(_ text: String) async throws {
        guard script.usesInputMethod else {
            for character in text {
                try await press(character)
                await pause(typingInterval)
            }
            return
        }
        for piece in GhostTypingScript.inputMethodPieces(of: text) {
            try await surface.commit(piece)
            lastKeyTime = now()
            await pause(typingInterval)
        }
    }

    private func press(_ character: Character) async throws {
        try await surface.press(character)
        lastKeyTime = now()
    }

    private func now() -> Double { Date().timeIntervalSince1970 }

    private func pause(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}

enum GhostTypingScenarioError: Error, CustomStringConvertible {
    case noGhost

    var description: String { "No ghost appeared within 90 s of typing." }
}
