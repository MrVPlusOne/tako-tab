import AppKit
import Combine
import Foundation

/// File overview:
/// Feeds the completion log (`CompletionLogStore`) from the suggestion pipeline: one record per
/// finished request, with what the user took from it and the text they kept after it filled in
/// afterwards. Records are stored only while debug recording is on (`CotabbyDebugOptions.isRecording`),
/// but every suggestion is followed until the text the user kept after it is known, always, so
/// its Tab presses can be judged for the keystrokes-saved counters (`onTabsJudged`). Secure fields
/// are never followed or recorded.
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
    /// Flagging follows the latest result of either kind. Ordinary overlay callbacks remain
    /// bound to the ordinary record while a pinyin card has its own presentation lifetime.
    private var latestFlaggableID: String?
    /// When the latest record's suggestion appeared, while it is still on screen.
    private var latestShownAt: Date?
    private var cancellables = Set<AnyCancellable>()

    /// A suggestion waiting for the text the user keeps after it, with how far it reached on screen,
    /// how much of it the user took and what each Tab press inserted, all counted from its
    /// request's caret. `recordID` is nil when debug recording is off: the suggestion is only
    /// judged, not stored.
    ///
    /// A suggestion can appear a few letters past that caret: letters typed while the model was
    /// still answering are taken off its front (`TypingPredictionCandidate.rebased`), and its
    /// session starts at the later caret, `anchor`. Those letters (`lead`) count as typed through,
    /// so what was displayed and each Tab press are placed after them. Matched by the request's
    /// caret instead, such a suggestion's Tabs were never judged (before Dec 8, 2026), and most
    /// suggestions that finish the word being typed appear this way.
    private struct Pending {
        let recordID: String?
        let app: UsageApp
        /// The model that made the suggestion, whose statistics its Tab presses count for.
        let model: String?
        let precedingText: String
        let anchor: String
        let lead: String
        let createdAt: Date
        var displayed: String
        var takenCount = 0
        var tabbed: [Range<Int>] = []
        /// The text after the caret at the latest check, kept for when the record stops waiting.
        var lastTyped: String?
    }

    /// Called with what a suggestion's Tab presses saved, once the text the user kept after it is
    /// known (`SuggestionQualityMetricsStore.recordJudgedTabs`). Suggestions without a Tab press
    /// are not reported. The last argument is the model that made the suggestion.
    var onTabsJudged: ((TabKeystrokeSavings, UsageApp, String?) -> Void)?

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

    var isEnabled: Bool { CotabbyDebugOptions.isRecording(defaults) }

    /// `shown` is the session the result put on screen, nil when nothing was shown.
    func record(_ request: SuggestionRequest, result: SuggestionResult, shown: ActiveSuggestionSession?, hiddenReason: String?) {
        guard !request.context.isSecure else { return }
        let context = request.context
        let fieldKey = Self.fieldKey(context.elementIdentifier, context.focusChangeSequence)
        let now = clock()
        let shownText = shown?.remainingText
        dropExpiredPending(now: now)
        let id = isEnabled ? storeRecord(request, result: result, shownText: shownText, hiddenReason: hiddenReason) : nil
        // The full field text, not the prompt's window of it: in a long field the window starts
        // mid-document, and the live text would never start with it.
        let anchor = shown?.baseContext.precedingText ?? context.precedingText
        let lead = anchor.hasPrefix(context.precedingText) ? String(anchor.dropFirst(context.precedingText.count)) : ""
        pending[fieldKey, default: []].append(Pending(
            recordID: id, app: UsageApp(bundleIdentifier: context.bundleIdentifier, name: context.applicationName),
            model: modelName(), precedingText: context.precedingText, anchor: lead.isEmpty ? context.precedingText : anchor, lead: lead,
            createdAt: now, displayed: lead + (shownText ?? "")
        ))
        if let shown { noteDisplayed(shown) }
    }

    /// Stores the record of a finished request and returns its id.
    private func storeRecord(
        _ request: SuggestionRequest, result: SuggestionResult, shownText: String?, hiddenReason: String?,
        pinyin: CompletionRecord.Pinyin? = nil
    ) -> String {
        let now = clock()
        let context = request.context
        let fieldKey = Self.fieldKey(context.elementIdentifier, context.focusChangeSequence)
        let settings = CompletionRecord.Settings(
            model: modelName(), temperature: request.temperature, topK: request.topK, topP: request.topP,
            minP: request.minP, repetitionPenalty: request.repetitionPenalty, maxTokens: request.maxPredictionTokens
        )
        let trace = result.trace
        let dedupeKey = StableHash.hex([
            request.prompt, settings.model ?? "", "\(settings.maxTokens)", "\(settings.temperature)",
            "\(request.suggestionTokenLimit ?? 0)"
        ].joined(separator: "\u{1}"))
        let id = UUID().uuidString
        // Every key of a composition uses one frozen prompt, and a second attempt can have a
        // different outcome. A card has its own ID from presentation through confirmed insertion.
        var record = CompletionRecord(
            id: id, dedupeKey: pinyin == nil ? dedupeKey : id, createdAt: now, lastSeenAt: now,
            applicationName: context.applicationName, bundleIdentifier: context.bundleIdentifier,
            windowTitle: context.windowTitle, prompt: request.prompt, promptSource: request.promptSource, pinyin: pinyin,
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
        let stored = store.add(record, screenshot: capture?.image)
        latestFlaggableID = stored
        if pinyin == nil {
            latestID = stored
            latestShownAt = shownText == nil ? nil : now
        }
        return stored
    }

    func recordPinyin(
        _ request: SuggestionRequest, result: SuggestionResult, search: CompletionRecord.Pinyin, hiddenReason: String?
    ) -> String? {
        guard isEnabled, !request.context.isSecure else { return nil }
        return storeRecord(request, result: result, shownText: hiddenReason == nil ? result.text : nil,
                           hiddenReason: hiddenReason, pinyin: search)
    }

    /// A late AX publication can verify a result that was already recorded as hidden.
    /// Keep a single record and measure visible time from the actual presentation.
    func showPinyinRecord(_ id: String, text: String, nextTab: String) {
        let now = clock()
        store.update(id) { value in
            value.output.shown = text
            value.output.hiddenReason = nil
            value.pinyin?.nextTab = nextTab
            value.lastSeenAt = now
        }
    }

    /// The first Tab is not accepted until the host publishes it. A remaining ordinary tail
    /// then uses the committed caret as its anchor and can update this same record on later Tabs.
    func endPinyinRecord(_ id: String, context: FocusedInputContext, accepted: String?, reason: String) {
        guard let record = store.record(withID: id), let shown = record.output.shown else { return }
        let now = clock()
        store.update(id) { value in
            value.outcome.visibleMilliseconds = Int(now.timeIntervalSince(record.lastSeenAt) * 1000)
            value.outcome.displayedText = shown
            value.outcome.hiddenBy = accepted == nil ? reason : nil
            if let accepted {
                value.outcome.acceptedText = accepted
                value.outcome.takenCharacters = accepted.count
                value.outcome.tabbedSpans = [.init(start: 0, end: accepted.count)]
            }
        }
        guard let accepted else { return }
        let key = Self.fieldKey(context.elementIdentifier, context.focusChangeSequence)
        dropExpiredPending(now: now)
        pending[key, default: []].append(Pending(
            recordID: id, app: UsageApp(bundleIdentifier: context.bundleIdentifier, name: context.applicationName),
            model: record.settings.model, precedingText: context.precedingText, anchor: context.precedingText + accepted,
            lead: accepted, createdAt: now, displayed: shown, takenCount: accepted.count, tabbed: [0..<accepted.count]
        ))
        latestID = id
        latestShownAt = nil
    }

    /// `text` was accepted with Tab from `session`, before it advanced past it. It goes to the
    /// record of that suggestion (found by the text it was made for), not simply the latest one: a
    /// newer request's record would otherwise collect another suggestion's Tabs.
    func noteAccepted(_ text: String, from session: ActiveSuggestionSession) {
        latestShownAt = nil
        let (key, index) = pendingIndex(for: session) ?? follow(session)
        guard let entry = pending[key]?[index] else { return }
        let start = entry.lead.count + session.consumedCharacterCount
        let span = CompletionRecord.Span(start: start, end: start + text.count)
        pending[key]?[index].takenCount = max(entry.takenCount, span.end)
        pending[key]?[index].tabbed.append(span.start..<span.end)
        guard let recordID = entry.recordID else { return }
        store.update(recordID) { record in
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
        let displayed = entry.lead + String(session.fullText.prefix(session.consumedCharacterCount)) + session.remainingText
        let taken = entry.lead.count + session.consumedCharacterCount
        guard displayed.count > entry.displayed.count || taken > entry.takenCount else { return }
        if displayed.count > entry.displayed.count { pending[key]?[index].displayed = displayed }
        pending[key]?[index].takenCount = max(entry.takenCount, taken)
        guard let recordID = entry.recordID else { return }
        store.update(recordID) { record in
            if displayed.count > (record.outcome.displayedText ?? "").count { record.outcome.displayedText = displayed }
            if taken > (record.outcome.takenCharacters ?? 0) { record.outcome.takenCharacters = taken }
        }
    }

    /// Starts following a suggestion no request was recorded for (one restored from the recent-
    /// suggestion cache, or a stream's first words Tabbed before its request finished), so its Tab
    /// presses are judged too. Nothing is stored for it.
    private func follow(_ session: ActiveSuggestionSession) -> (String, Int) {
        let context = session.baseContext
        let key = Self.fieldKey(context.elementIdentifier, context.focusChangeSequence)
        pending[key, default: []].append(Pending(
            recordID: nil, app: UsageApp(bundleIdentifier: context.bundleIdentifier, name: context.applicationName),
            model: modelName(), precedingText: context.precedingText, anchor: context.precedingText, lead: "", createdAt: clock(),
            displayed: String(session.fullText.prefix(session.consumedCharacterCount)) + session.remainingText
        ))
        return (key, pending[key, default: []].count - 1)
    }

    /// The waiting record made for `session`'s suggestion: same field, same caret it was shown at.
    private func pendingIndex(for session: ActiveSuggestionSession) -> (String, Int)? {
        let context = session.baseContext
        let key = Self.fieldKey(context.elementIdentifier, context.focusChangeSequence)
        guard let index = pending[key]?.lastIndex(where: { $0.anchor == context.precedingText }) else { return nil }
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
        guard let latestID = latestFlaggableID else {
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
            switch CompletionContinuation.after(entry.precedingText, in: context.precedingText, suggestionLength: entry.displayed.count) {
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

    /// A suggestion that stops waiting before the usual amount was written after it (the user
    /// stopped typing, sent or cleared the message, left the field, or edited earlier text) is
    /// judged by the last text seen: nothing later will change what they kept. Its record gets
    /// that text only when it already went past the end of the suggestion, the usual condition for
    /// comparing the two.
    private func finishExpired(_ entry: Pending) {
        guard let typed = entry.lastTyped else { return }
        finish(entry, kept: typed, recordsKeptText: CompletionContinuation.isPast(typed, suggestionLength: entry.displayed.count))
    }

    private func finish(_ entry: Pending, kept: String, recordsKeptText: Bool = true) {
        if recordsKeptText, let recordID = entry.recordID { store.update(recordID) { $0.outcome.typedNext = kept } }
        guard !entry.tabbed.isEmpty else { return }
        onTabsJudged?(TabKeystrokeSavings(displayed: entry.displayed, tabbed: entry.tabbed, kept: kept), entry.app, entry.model)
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
        let spacelessLength = typed.filter(SuggestionUnits.isSpaceless).count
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
        return words >= wordsAfter || endsSentence || past.filter(SuggestionUnits.isSpaceless).count >= 10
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
