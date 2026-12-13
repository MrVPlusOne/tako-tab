import Foundation

/// File overview:
/// One logged completion request: what the model was given (the exact prompt and the inputs it was
/// built from), what it did (token by token), what the user saw, and what the user did next.
/// Stored as one JSON file per record by `CompletionLogStore`.
nonisolated struct CompletionRecord: Codable, Equatable, Identifiable, Sendable {
    /// The pieces the prompt was built from, so the viewer can show where each one landed.
    nonisolated struct Inputs: Codable, Equatable, Sendable {
        var typedText: String
        var textAfterCaret: String
        var screenText: String?
        var languageInstruction: String?
        /// "6 tokens"; older records hold the retired word-count preset ("2-4").
        var lengthPreset: String?
    }

    /// Historical cards retain their original conversion metadata when saved or reopened.
    enum RecordedPinyinScheme: String, Codable, Sendable { case fullPinyin, sogouShuangpin }
    enum PinyinReading: String, Codable, Sendable { case chinese, english }

    /// The input-method request that produced a card. Ordinary and older records omit it.
    nonisolated struct Pinyin: Codable, Equatable, Sendable {
        let keys: String
        let scheme: RecordedPinyinScheme
        let reading: PinyinReading?
        let matched: String?
        var nextTab: String?
    }

    nonisolated struct Settings: Codable, Equatable, Sendable {
        var model: String?
        var temperature: Double
        var topK: Int
        var topP: Double
        var minP: Double
        var repetitionPenalty: Double
        var maxTokens: Int
    }

    nonisolated struct Output: Codable, Equatable, Sendable {
        var raw: String
        /// What the ghost showed; nil when nothing was shown.
        var shown: String?
        /// Why nothing (or less) was shown: the normalizer's suppression, or the overlay's reason.
        var hiddenReason: String?
        var latencyMilliseconds: Int
        /// When the first complete word was decoded, for streamed local requests.
        var firstWordMilliseconds: Int?
        var trace: GenerationTrace?
    }

    nonisolated struct Outcome: Codable, Equatable, Sendable {
        /// Text the user took from the suggestion with Tab.
        var acceptedText = ""
        /// The text the user kept after this point: the field after the caret, read once they had
        /// written past the end of the suggestion (`CompletionContinuation`), so a word taken with
        /// Tab and then deleted is not in it. Older records (before Dec 4, 2026) read it after
        /// five words or a sentence end, which could be before such a deletion.
        var typedNext: String?
        /// Why a shown suggestion went away before anything was accepted (the user typing past it,
        /// a dismissal, a focus or screen change), and how long it had been on screen.
        var hiddenBy: String?
        var visibleMilliseconds: Int?
        /// The furthest the suggestion reached on screen, from the caret it was made for: what was
        /// shown first plus the words revealed as the user accepted or typed through it (the decoded
        /// lookahead and refills). When the suggestion appeared only after the user had typed a few
        /// more letters (letters typed while the model answered), it starts with those letters, which
        /// count as typed through; `Output.shown` starts after them. Records before Dec 8, 2026 lack
        /// these letters, and their Tab presses on such suggestions are missing. Nil in older records,
        /// which have only `Output.shown`.
        var displayedText: String?
        /// How many characters of `displayedText` the user took while the suggestion was up, with
        /// Tab or by typing the same, counted from the same caret. Nil in older records.
        var takenCharacters: Int?
        /// Which stretches of `displayedText` were taken with Tab (rather than typed through).
        var tabbedSpans: [Span]?
        /// Each background refill of this suggestion's buffer, in order.
        var refillParts: [Refill]?
    }

    /// A stretch of `Outcome.displayedText`, in characters from the suggestion's caret.
    nonisolated struct Span: Codable, Equatable, Sendable {
        var start: Int
        var end: Int
    }

    /// One background refill: what it added after the suggestion's buffer and how long it took.
    nonisolated struct Refill: Codable, Equatable, Sendable {
        /// Nil when it could not continue the suggestion (should not happen).
        var text: String?
        var milliseconds: Int?
        /// False when something else used the engine meanwhile and the refill read the
        /// suggestion's tokens again before decoding on.
        var resumedInPlace: Bool

        /// "added " the real", in 42 ms", for the viewer and the markdown.
        var summary: String {
            let added = text.map { "added \($0.debugDescription)" } ?? "could not continue the suggestion"
            let time = milliseconds.map { " in \($0) ms" } ?? ""
            return added + time + (resumedInPlace ? "" : ", read the suggestion again first")
        }
    }

    /// Where the focused field sat in the screen capture, in Vision's unit space (origin bottom-left),
    /// so the screen text can be read and selected again from the stored image.
    nonisolated struct ScreenGeometry: Codable, Equatable, Sendable {
        var focusBounds: CGRect?
        var composerBounds: CGRect?
        var fieldBounds: CGRect?
    }

    /// A rerun of the recorded prompt from the viewer, with other settings, an edited prompt or
    /// another model.
    nonisolated struct Replay: Codable, Equatable, Identifiable, Sendable {
        var id = UUID().uuidString
        var createdAt: Date
        var model: String?
        /// Nil in replays from before the token limit.
        var tokenLimit: Int?
        var maxTokens: Int
        /// The prompt when it was edited; nil when the recorded prompt was used.
        var editedPrompt: String?
        /// Whether it ran the fill-in-the-middle prompt; nil in replays from before Dec 8, 2026.
        var fillInTheMiddle: Bool?
        var raw: String
        var shown: String
        var latencyMilliseconds: Int
        var trace: GenerationTrace?
    }

    var id: String
    /// Same prompt, model and settings: a repeat of one request is counted, not stored again.
    var dedupeKey: String
    var createdAt: Date
    var lastSeenAt: Date
    var seenCount = 1
    var applicationName: String
    var bundleIdentifier: String
    var windowTitle: String?
    var prompt: String
    /// What the prompt was rendered from, so a replay can render it for another model (in the
    /// format that model reads). Nil in records before Dec 8, 2026, which replay `prompt` as is.
    var promptSource: SuggestionPromptSource?
    var pinyin: Pinyin?
    var inputs: Inputs
    var settings: Settings
    var output: Output
    var outcome = Outcome()
    /// File name of the screen capture in the log's `images` folder.
    var screenshotFile: String?
    var screenGeometry: ScreenGeometry?
    /// Saved records are kept permanently, as a hand-picked evaluation set.
    var saved = false
    var savedAt: Date?
    /// When the record left the recent window and joined the automatically kept evaluation set;
    /// nil while it is recent. Only records that know what the user typed next are kept, each
    /// with its screen capture.
    var keptAt: Date?
    var comment = ""
    var replays: [Replay] = []

    /// The log folder the record lives in; saving takes precedence over being kept.
    enum Folder: String { case recent, kept, saved }

    var folder: Folder {
        saved ? .saved : keptAt != nil ? .kept : .recent
    }

    /// How one stretch of the suggestion turned out. Suggestions are taken a word at a time, so
    /// one may be right for its first words and wrong after them.
    enum PartOutcome: Equatable {
        /// In the text the user kept: taken with Tab, typed the same, or taken and not yet judged.
        case accepted
        /// Taken with Tab or typed through, then removed: the text the user kept went on
        /// differently here or before it.
        case removed
        /// Never taken, and the user went on differently here or before it.
        case rejected
        /// Too little written after it yet (or the user moved on before they had).
        case unknown
    }

    struct Part: Equatable {
        let text: String
        let outcome: PartOutcome
    }

    /// The suggestion as far as it reached on screen, cut into the units one Tab takes
    /// (`SuggestionUnits.next(in:)`), each judged after the fact against the
    /// text the user kept (`typedNext`): a unit is accepted when that text starts with the
    /// suggestion through it (leading spaces aside) and its word does not run on ("I" is wrong when
    /// they kept "I'm"); from the first unit it contradicts on, units are removed when the user had
    /// taken them and rejected otherwise. Until the kept text is known, units the user took count
    /// as accepted and the rest as unknown. Empty when nothing was shown.
    var parts: [Part] {
        let shown = outcome.displayedText ?? output.shown ?? ""
        guard !shown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let kept = outcome.typedNext?.drop(while: \.isWhitespace)
        var parts: [Part] = []
        var rest = shown
        var covered = ""
        var diverged = false
        while !rest.isEmpty {
            var unit = SuggestionUnits.next(in: rest)
            if unit.isEmpty { unit = rest }
            rest.removeFirst(unit.count)
            covered += unit
            let taken = isTaken(covered)
            let judged = kept.map { Self.outcome(of: covered.drop(while: \.isWhitespace), against: $0) }
            diverged = diverged || judged == .rejected
            let verdict: PartOutcome = if diverged {
                taken ? .removed : .rejected
            } else if judged == .accepted || taken {
                .accepted
            } else {
                .unknown
            }
            parts.append(Part(text: unit, outcome: verdict))
        }
        return parts
    }

    /// What this suggestion's Tab presses saved, once the text the user kept after it is known;
    /// nil before that, and for records from before Tab stretches were kept.
    var tabSavings: TabKeystrokeSavings? {
        guard let kept = outcome.typedNext, let spans = outcome.tabbedSpans, !spans.isEmpty else { return nil }
        return TabKeystrokeSavings(
            displayed: outcome.displayedText ?? output.shown ?? "", tabbed: spans.map { $0.start..<$0.end }, kept: kept
        )
    }

    /// Whether the user took the suggestion through the end of `covered` while it was up. Older
    /// records know only the text accepted with Tab, and only when the user took nothing by typing
    /// first does it start at the suggestion's caret; a word it only begins does not count.
    private func isTaken(_ covered: String) -> Bool {
        if let taken = outcome.takenCharacters { return covered.count <= taken }
        let through = covered.drop(while: \.isWhitespace)
        let accepted = outcome.acceptedText.drop(while: \.isWhitespace)
        guard !through.isEmpty, accepted.hasPrefix(through) else { return false }
        let endsInWord = through.last.map { $0.isLetter || $0.isNumber } ?? false
        let next = accepted.dropFirst(through.count).first
        return !(endsInWord && next.map { $0.isLetter || $0.isNumber } == true)
    }

    private static func outcome(of suggestion: Substring, against typed: Substring) -> PartOutcome {
        guard typed.hasPrefix(suggestion) else { return suggestion.hasPrefix(typed) ? .unknown : .rejected }
        let endsInWord = suggestion.last.map { $0.isLetter || $0.isNumber } ?? false
        guard endsInWord else { return .accepted }
        // Typed text that stops right at the word's end may still go on with it.
        guard let next = typed.dropFirst(suggestion.count).first else { return .unknown }
        return next.isLetter || next.isNumber || "'’".contains(next) ? .rejected : .accepted
    }

    /// The token limit the suggestion was shown with; an older record's word-count preset is read
    /// as its token-limit equivalent.
    var tokenLimit: Int {
        guard let preset = inputs.lengthPreset else { return 6 }
        if preset.hasSuffix(" tokens"), let limit = Int(preset.dropLast(" tokens".count)) { return limit }
        return SuggestionLength.presetTokenLimits[preset] ?? 6
    }

    /// The markdown lines for how each part turned out, where the time went and each refill.
    private var markdownOutcomeAndLatency: [String] {
        let partList = parts.map { part -> String in
            let verdict = switch part.outcome {
            case .accepted: "accepted"
            case .removed: "taken, then removed"
            case .rejected: "rejected"
            case .unknown: "unknown"
            }
            return "`\(part.text)` \(verdict)"
        }
        let firstWord = output.firstWordMilliseconds.map { "\($0) ms" } ?? "not recorded"
        var lines = [
            "- Outcome by part: " + partList.joined(separator: " · "),
            "- Latency: first word \(firstWord), whole decode \(output.latencyMilliseconds) ms"
        ]
        for (index, refill) in (outcome.refillParts ?? []).enumerated() {
            lines.append("- Refill \(index + 1): \(refill.summary)")
        }
        return lines
    }

    /// The prompt as the model read it: a fill-in-the-middle prompt with its infill tokens written
    /// out (the stored prompt marks them with characters no text contains, `FillInTheMiddlePrompt`).
    var displayPrompt: String { FillInTheMiddlePrompt.displayText(prompt) }

    /// "Prompt", or "Prompt (fill-in-the-middle)" when the request used the opt-in infill prompt.
    var promptFormatTitle: String {
        FillInTheMiddlePrompt.isFillInTheMiddle(prompt) ? "Prompt (fill-in-the-middle)" : "Prompt"
    }

    /// Markdown for pasting into a chat with an AI to analyse the completion.
    var markdown: String {
        var lines = [
            "## Completion \(id.prefix(8)): \(applicationName)\(windowTitle.map { " · \($0)" } ?? "")",
            "",
            "- Time: \(ISO8601DateFormatter().string(from: createdAt)) (seen \(seenCount)x)",
            "- Model: \(settings.model ?? "unknown"), "
                + "length \(inputs.lengthPreset ?? "n/a"), max tokens \(settings.maxTokens)",
            "- Shown: \(output.shown.map { "`\($0)`" } ?? "nothing") \(output.hiddenReason.map { "(\($0))" } ?? "")",
            "- Stop reason: \(output.trace?.stopReason ?? "n/a"); prompt \(output.trace?.promptTokens ?? 0) tokens, "
                + "\(output.trace?.reusedPromptTokens ?? 0) reused\(output.trace?.rebuildReason.map { " (reread: \($0))" } ?? "")",
            "- Accepted: `\(outcome.acceptedText)`; kept after it: \(outcome.typedNext.map { "`\($0)`" } ?? "unknown")"
        ]
        lines += markdownOutcomeAndLatency
        if let hiddenBy = outcome.hiddenBy {
            lines.append("- Went away after \(outcome.visibleMilliseconds ?? 0) ms: \(hiddenBy)")
        }
        if !comment.isEmpty { lines.append("- Comment: \(comment)") }
        if let trace = output.trace {
            let tokens = trace.tokens.map { token in
                "`\(token.text)` \(String(format: "%.0f%%", token.probability * 100))\(token.milliseconds.map { " at \($0) ms" } ?? "")"
            }
            lines.append("- Tokens: " + tokens.joined(separator: " · ")
                + (trace.rejected.map { " · stopped before `\($0.text)` \(String(format: "%.0f%%", $0.probability * 100))" } ?? ""))
        }
        lines += ["", "### \(promptFormatTitle)", "", "````", displayPrompt, "````"]
        for replay in replays {
            lines.append("- Replay (\(replay.model ?? "model")"
                + "\(replay.editedPrompt == nil ? "" : ", edited prompt")): `\(replay.shown)`")
        }
        return lines.joined(separator: "\n")
    }
}
