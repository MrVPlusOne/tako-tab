import AppKit
import Combine
import Foundation

/// File overview:
/// Feeds the completion log (`CompletionLogStore`) from the suggestion pipeline: one record per
/// finished request, with what the user took from it and the text they kept after it filled in
/// afterwards. On by default ("Record completions" in the menu); secure fields are never recorded.
@MainActor
final class CompletionLogRecorder: SuggestionCompletionLogging {
    // Deinit runs off the main actor: see `OverlayController` on the macOS 15 back-deploy abort.
    nonisolated deinit {}

    let store: CompletionLogStore
    private let defaults: UserDefaults
    private let clock: () -> Date
    private let modelName: () -> String?
    /// Every record per field still waiting for the text the user keeps after it. Typing fast
    /// records a completion at nearly every keystroke, and each one is filled in, not only the newest.
    private var pending: [String: [Pending]] = [:]
    /// The field text each field's waiting records were last checked against, so an unchanged
    /// field costs nothing per focus poll.
    private var checkedText: [String: String] = [:]
    private var latestID: String?
    /// When the latest record's suggestion appeared, while it is still on screen.
    private var latestShownAt: Date?
    private var cancellables = Set<AnyCancellable>()

    /// A record waiting for the text the user keeps after it, with how far its suggestion reached
    /// on screen and how much of it the user took, both counted from its caret.
    private struct Pending {
        let recordID: String
        let precedingText: String
        let createdAt: Date
        var displayedCount: Int
        var takenCount = 0
        /// The text after the caret at the latest check, kept for when the record stops waiting.
        var lastTyped: String?
    }

    /// Called with the words a record's suggestion had taken with Tab and how many the user kept,
    /// once the text they kept is known (`SuggestionQualityMetricsStore.recordTabbedWords`).
    var onTabbedWordsJudged: ((_ tabbed: Int, _ kept: Int) -> Void)?

    init(
        store: CompletionLogStore,
        focusPublisher: AnyPublisher<FocusSnapshot, Never>,
        defaults: UserDefaults = .standard,
        clock: @escaping () -> Date = Date.init,
        modelName: @escaping () -> String? = { nil }
    ) {
        self.store = store
        self.defaults = defaults
        self.clock = clock
        self.modelName = modelName
        focusPublisher
            .sink { [weak self] snapshot in
                if let context = snapshot.context { self?.observe(context) }
            }
            .store(in: &cancellables)
    }

    var isEnabled: Bool { LlamaSuggestionEngine.resolvedRecordsCompletions(defaults) }

    func record(_ request: SuggestionRequest, result: SuggestionResult, shownText: String?, hiddenReason: String?) {
        guard isEnabled, !request.context.isSecure else { return }
        let context = request.context
        let fieldKey = Self.fieldKey(context.elementIdentifier, context.focusChangeSequence)
        let now = clock()
        let settings = CompletionRecord.Settings(
            model: modelName(), temperature: request.temperature, topK: request.topK, topP: request.topP,
            minP: request.minP, repetitionPenalty: request.repetitionPenalty, maxTokens: request.maxPredictionTokens
        )
        let trace = result.trace
        let dedupeKey = StableHash.hex([
            request.prompt, settings.model ?? "", "\(settings.maxTokens)", "\(settings.temperature)",
            "\(trace?.certaintyFloor ?? -1)", "\(request.suggestionTokenLimit ?? 0)"
        ].joined(separator: "\u{1}"))
        var record = CompletionRecord(
            id: UUID().uuidString, dedupeKey: dedupeKey, createdAt: now, lastSeenAt: now,
            applicationName: context.applicationName, bundleIdentifier: context.bundleIdentifier,
            windowTitle: context.windowTitle, prompt: request.prompt,
            inputs: .init(
                typedText: request.prefixText,
                textAfterCaret: String(context.trailingText.prefix(request.maxSuffixCharacters)),
                screenText: request.visualContextSummary,
                languageInstruction: request.languageInstruction,
                lengthPreset: request.suggestionTokenLimit.map { "\($0) tokens" }
            ),
            settings: settings,
            output: .init(
                raw: result.rawText, shown: shownText,
                hiddenReason: shownText == nil ? (result.suppressionReason ?? hiddenReason) : nil,
                latencyMilliseconds: Int((result.latency * 1000).rounded()),
                firstWordMilliseconds: result.firstWordLatency.map { Int(($0 * 1000).rounded()) }, trace: trace
            )
        )
        let capture = request.visualContextSummary.flatMap {
            ScreenCaptureMemory.shared.capture(for: fieldKey, screenText: $0)
        }
        record.screenGeometry = capture?.geometry
        let id = store.add(record, screenshot: capture?.image)
        latestID = id
        latestShownAt = shownText == nil ? nil : now
        // The full field text, not the prompt's window of it: in a long field the window starts
        // mid-document, and the live text would never start with it.
        dropExpiredPending(now: now)
        pending[fieldKey, default: []].append(Pending(
            recordID: id, precedingText: context.precedingText, createdAt: now, displayedCount: shownText?.count ?? 0
        ))
    }

    /// `text` was accepted with Tab from `session`, before it advanced past it. It goes to the
    /// record of that suggestion (found by the text it was made for), not simply the latest one: a
    /// newer request's record would otherwise collect another suggestion's Tabs.
    func noteAccepted(_ text: String, from session: ActiveSuggestionSession) {
        latestShownAt = nil
        guard let (key, index) = pendingIndex(for: session), let entry = pending[key]?[index] else { return }
        let span = CompletionRecord.Span(start: session.consumedCharacterCount, end: session.consumedCharacterCount + text.count)
        pending[key]?[index].takenCount = max(entry.takenCount, span.end)
        store.update(entry.recordID) { record in
            record.outcome.acceptedText += text
            record.outcome.takenCharacters = max(record.outcome.takenCharacters ?? 0, span.end)
            record.outcome.tabbedSpans = (record.outcome.tabbedSpans ?? []) + [span]
        }
    }

    func noteRefill(added text: String?, latency: TimeInterval?, resumedInPlace: Bool) {
        guard let latestID else { return }
        let refill = CompletionRecord.Refill(
            text: text, milliseconds: latency.map { Int(($0 * 1000).rounded()) }, resumedInPlace: resumedInPlace
        )
        store.update(latestID) { $0.outcome.refillParts = ($0.outcome.refillParts ?? []) + [refill] }
    }

    /// Keeps how far a suggestion reached on screen (the text from its caret through the end of
    /// what the ghost shows now) and how much of it the user has taken by typing through it, in the
    /// record made for it. A session no waiting record was made for is skipped (a new suggestion's
    /// first streamed word arrives before its own record), and only growth is written, so following
    /// a suggestion keystroke by keystroke rewrites nothing.
    func noteDisplayed(_ session: ActiveSuggestionSession) {
        guard let (key, index) = pendingIndex(for: session), let entry = pending[key]?[index] else { return }
        let displayed = String(session.fullText.prefix(session.consumedCharacterCount)) + session.remainingText
        let taken = session.consumedCharacterCount
        guard displayed.count > entry.displayedCount || taken > entry.takenCount else { return }
        pending[key]?[index].displayedCount = max(entry.displayedCount, displayed.count)
        pending[key]?[index].takenCount = max(entry.takenCount, taken)
        store.update(entry.recordID) { record in
            if displayed.count > (record.outcome.displayedText ?? "").count { record.outcome.displayedText = displayed }
            if taken > (record.outcome.takenCharacters ?? 0) { record.outcome.takenCharacters = taken }
        }
    }

    /// The waiting record made for `session`'s suggestion: same field, same text before the caret.
    private func pendingIndex(for session: ActiveSuggestionSession) -> (String, Int)? {
        let context = session.baseContext
        let key = Self.fieldKey(context.elementIdentifier, context.focusChangeSequence)
        guard let index = pending[key]?.lastIndex(where: { $0.precedingText == context.precedingText }) else { return nil }
        return (key, index)
    }

    /// The first reason the latest shown suggestion left the screen without being accepted.
    func noteHidden(_ reason: String) {
        guard let latestID, let shownAt = latestShownAt else { return }
        latestShownAt = nil
        let visible = Int(clock().timeIntervalSince(shownAt) * 1000)
        store.update(latestID) { record in
            record.outcome.hiddenBy = reason
            record.outcome.visibleMilliseconds = visible
        }
    }

    /// Marks the most recent completion as saved, from the keyboard while typing.
    func flagLatest() {
        guard let latestID else {
            NSSound.beep()
            return
        }
        store.update(latestID) { record in
            record.saved = true
            record.savedAt = clock()
            if record.comment.isEmpty { record.comment = "Flagged while typing" }
        }
        NSSound(named: "Tink")?.play()
    }

    /// Fills in the text the user kept after each recorded point once they have written past its
    /// suggestion, or gives up on one when they edited before it.
    func observe(_ context: FocusedInputSnapshot) {
        let key = Self.fieldKey(context.elementIdentifier, context.focusChangeSequence)
        guard let waiting = pending[key], checkedText[key] != context.precedingText else { return }
        checkedText[key] = context.precedingText
        let now = clock()
        var stillWaiting: [Pending] = []
        for var entry in waiting {
            guard now.timeIntervalSince(entry.createdAt) < Self.pendingLifetime else {
                finishExpired(entry)
                continue
            }
            switch CompletionContinuation.after(entry.precedingText, in: context.precedingText, suggestionLength: entry.displayedCount) {
            case let .waiting(typed):
                entry.lastTyped = typed
                stillWaiting.append(entry)
            case .diverged:
                finishExpired(entry)
            case let .complete(typed):
                finish(entry, kept: typed)
            }
        }
        pending[key] = stillWaiting.isEmpty ? nil : stillWaiting
        if stillWaiting.isEmpty { checkedText[key] = nil }
    }

    /// How long a record waits for the text the user keeps.
    private static let pendingLifetime: TimeInterval = 300

    /// Forgets records that waited too long, including those of fields that are never seen again,
    /// keeping what was last seen when the user had already written past the suggestion.
    private func dropExpiredPending(now: Date) {
        pending = pending.compactMapValues { entries in
            let live = entries.filter { now.timeIntervalSince($0.createdAt) < Self.pendingLifetime }
            entries.filter { now.timeIntervalSince($0.createdAt) >= Self.pendingLifetime }.forEach(finishExpired)
            return live.isEmpty ? nil : live
        }
        checkedText = checkedText.filter { pending[$0.key] != nil }
    }

    /// A record that stops waiting before the usual amount was written after it still gets the
    /// last text seen, when that already went past the end of its suggestion: the user finished
    /// with it, then stopped typing, left the field, or edited earlier text.
    private func finishExpired(_ entry: Pending) {
        guard let typed = entry.lastTyped, CompletionContinuation.isPast(typed, suggestionLength: entry.displayedCount) else { return }
        finish(entry, kept: typed)
    }

    private func finish(_ entry: Pending, kept: String) {
        store.update(entry.recordID) { $0.outcome.typedNext = kept }
        guard let judged = store.record(withID: entry.recordID)?.tabbedWordsKept, judged.tabbed > 0 else { return }
        onTabbedWordsJudged?(judged.tabbed, judged.kept)
    }

    nonisolated static func fieldKey(_ elementIdentifier: String, _ focusChangeSequence: UInt64) -> String {
        "\(elementIdentifier)#\(focusChangeSequence)"
    }
}

/// The text the user kept after a recorded point, once it can be compared with the suggestion:
/// enough of it (five words, a sentence end after at least one word, or 40 characters of
/// space-free script) and past the end of the suggestion (`isPast`), so a word taken with Tab and
/// deleted right away is gone from it. Text that no longer starts with the recorded text means
/// the user edited earlier text.
nonisolated enum CompletionContinuation: Equatable {
    /// Not enough yet; carries the text after the recorded point so far.
    case waiting(String)
    case diverged
    case complete(String)

    /// `suggestionLength` is how far the suggestion reached on screen, in characters from the
    /// recorded point.
    static func after(_ original: String, in live: String, suggestionLength: Int = 0) -> CompletionContinuation {
        guard live.hasPrefix(original) else { return .diverged }
        let typed = String(live.dropFirst(original.count))
        let words = typed.split(whereSeparator: \.isWhitespace)
        let endsSentence = typed.contains { ".!?。！？\n".contains($0) } && !words.isEmpty
        let spacelessLength = typed.filter { SuggestionWords.isSpaceless($0) }.count
        guard words.count >= 5 || endsSentence || spacelessLength >= 40,
              isPast(typed, suggestionLength: suggestionLength, wordsAfter: 2) else { return .waiting(typed) }
        return .complete(typed)
    }

    /// Whether `typed` goes on past the suggestion's end with `wordsAfter` words, or a sentence
    /// end, or 10 characters of space-free script: by then the user has moved on from it, and one
    /// word is enough once they have stopped (`wordsAfter: 1`, a finished word).
    static func isPast(_ typed: String, suggestionLength: Int, wordsAfter: Int = 1) -> Bool {
        guard typed.count > suggestionLength else { return false }
        let past = typed.dropFirst(suggestionLength)
        var words = past.split(whereSeparator: \.isWhitespace).count
        // The last word counts only once it is finished.
        if let last = past.last, last.isLetter || last.isNumber { words -= 1 }
        let endsSentence = past.contains { ".!?。！？\n".contains($0) }
        return words >= wordsAfter || endsSentence || past.filter { SuggestionWords.isSpaceless($0) }.count >= 10
    }
}

/// The latest screen captures, each with the screen text made from it, kept so the completion log
/// can store the picture a suggestion's screen text came from. That text is held steady while the
/// user types (`ScreenTextPin`), so it can come from an older capture than the newest one. Holds a
/// few images; written from the capture pipeline.
nonisolated final class ScreenCaptureMemory: @unchecked Sendable {
    struct Capture {
        let fieldKey: String
        let screenText: String
        let image: CGImage
        let geometry: CompletionRecord.ScreenGeometry
    }

    static let shared = ScreenCaptureMemory()
    private let lock = NSLock()
    private var captures: [Capture] = []

    func remember(_ capture: Capture) {
        lock.lock()
        defer { lock.unlock() }
        captures.removeAll { $0.fieldKey == capture.fieldKey && $0.screenText == capture.screenText }
        captures.append(capture)
        if captures.count > 4 { captures.removeFirst() }
    }

    /// The field's capture that `screenText` was made from (a request may carry a shortened
    /// prefix of it), else the field's newest capture.
    func capture(for fieldKey: String, screenText: String) -> Capture? {
        lock.lock()
        defer { lock.unlock() }
        let field = captures.filter { $0.fieldKey == fieldKey }
        return field.last { $0.screenText.hasPrefix(screenText) } ?? field.last
    }
}
