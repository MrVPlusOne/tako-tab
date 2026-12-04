import AppKit
import Combine
import Foundation

/// File overview:
/// Feeds the completion log (`CompletionLogStore`) from the suggestion pipeline: one record per
/// finished request, with what the user accepted and what they typed next filled in afterwards.
/// On by default ("Record completions" in the menu); secure fields are never recorded.
@MainActor
final class CompletionLogRecorder: SuggestionCompletionLogging {
    // Deinit runs off the main actor: see `OverlayController` on the macOS 15 back-deploy abort.
    nonisolated deinit {}

    let store: CompletionLogStore
    private let defaults: UserDefaults
    private let clock: () -> Date
    private let modelName: () -> String?
    /// Every record per field still waiting for the user's next words. Typing fast records a
    /// completion at nearly every keystroke, and each one is filled in, not only the newest.
    private var pending: [String: [Pending]] = [:]
    /// The field text each field's waiting records were last checked against, so an unchanged
    /// field costs nothing per focus poll.
    private var checkedText: [String: String] = [:]
    private var latestID: String?
    /// The field text before the caret the latest record's suggestion was made for, how many
    /// characters of the suggestion from there have been on screen so far, and how many of those the
    /// user has taken (typed through or accepted).
    private var latestPrecedingText: String?
    private var latestDisplayedCount = 0
    private var latestTakenCount = 0
    /// When the latest record's suggestion appeared, while it is still on screen.
    private var latestShownAt: Date?
    private var cancellables = Set<AnyCancellable>()

    private struct Pending {
        let recordID: String
        let precedingText: String
        let createdAt: Date
    }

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
        latestPrecedingText = context.precedingText
        latestDisplayedCount = 0
        latestTakenCount = 0
        // The full field text, not the prompt's window of it: in a long field the window starts
        // mid-document, and the live text would never start with it.
        dropExpiredPending(now: now)
        pending[fieldKey, default: []].append(Pending(recordID: id, precedingText: context.precedingText, createdAt: now))
    }

    /// `text` was accepted with Tab from `session`, before it advanced past it.
    func noteAccepted(_ text: String, from session: ActiveSuggestionSession) {
        guard let latestID else { return }
        latestShownAt = nil
        let taken = isLatest(session) ? session.consumedCharacterCount + text.count : nil
        store.update(latestID) { record in
            record.outcome.acceptedText += text
            if let taken { record.outcome.takenCharacters = max(record.outcome.takenCharacters ?? 0, taken) }
        }
    }

    func noteRefill(added text: String?, latency: TimeInterval?, resumedInPlace: Bool) {
        guard let latestID else { return }
        let refill = CompletionRecord.Refill(
            text: text, milliseconds: latency.map { Int(($0 * 1000).rounded()) }, resumedInPlace: resumedInPlace
        )
        store.update(latestID) { $0.outcome.refillParts = ($0.outcome.refillParts ?? []) + [refill] }
    }

    /// Keeps how far the latest suggestion reached on screen (the text from its caret through the
    /// end of what the ghost shows now) and how much of it the user has taken by typing through it. Only a session made for the latest record's text counts (a
    /// new suggestion's first streamed word arrives before its own record), and only growth is
    /// written, so following a suggestion keystroke by keystroke rewrites nothing.
    func noteDisplayed(_ session: ActiveSuggestionSession) {
        guard let latestID, isLatest(session) else { return }
        let displayed = String(session.fullText.prefix(session.consumedCharacterCount)) + session.remainingText
        let taken = session.consumedCharacterCount
        guard displayed.count > latestDisplayedCount || taken > latestTakenCount else { return }
        latestDisplayedCount = max(latestDisplayedCount, displayed.count)
        latestTakenCount = max(latestTakenCount, taken)
        store.update(latestID) { record in
            if displayed.count > (record.outcome.displayedText ?? "").count { record.outcome.displayedText = displayed }
            if taken > (record.outcome.takenCharacters ?? 0) { record.outcome.takenCharacters = taken }
        }
    }

    /// Whether `session` is the suggestion of the latest record: made for the same text before the caret.
    private func isLatest(_ session: ActiveSuggestionSession) -> Bool {
        session.baseContext.precedingText == latestPrecedingText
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

    /// Fills in what the user typed after each recorded point, or gives up on one when they edited
    /// around it.
    func observe(_ context: FocusedInputSnapshot) {
        let key = Self.fieldKey(context.elementIdentifier, context.focusChangeSequence)
        guard let waiting = pending[key], checkedText[key] != context.precedingText else { return }
        checkedText[key] = context.precedingText
        let now = clock()
        let stillWaiting = waiting.filter { entry in
            guard now.timeIntervalSince(entry.createdAt) < Self.pendingLifetime else { return false }
            switch CompletionContinuation.after(entry.precedingText, in: context.precedingText) {
            case .waiting:
                return true
            case .diverged:
                return false
            case let .complete(typed):
                store.update(entry.recordID) { $0.outcome.typedNext = typed }
                return false
            }
        }
        pending[key] = stillWaiting.isEmpty ? nil : stillWaiting
        if stillWaiting.isEmpty { checkedText[key] = nil }
    }

    /// How long a record waits for the user's next words.
    private static let pendingLifetime: TimeInterval = 300

    /// Forgets records that waited too long, including those of fields that are never seen again.
    private func dropExpiredPending(now: Date) {
        pending = pending.compactMapValues { entries in
            let live = entries.filter { now.timeIntervalSince($0.createdAt) < Self.pendingLifetime }
            return live.isEmpty ? nil : live
        }
        checkedText = checkedText.filter { pending[$0.key] != nil }
    }

    nonisolated static func fieldKey(_ elementIdentifier: String, _ focusChangeSequence: UInt64) -> String {
        "\(elementIdentifier)#\(focusChangeSequence)"
    }
}

/// What the user typed after a recorded point, once there is enough of it to compare with the
/// suggestion: five words, a sentence end after at least one word, or 40 characters of space-free
/// script. Text that no longer starts with the recorded text means the user edited earlier text.
nonisolated enum CompletionContinuation: Equatable {
    case waiting
    case diverged
    case complete(String)

    static func after(_ original: String, in live: String) -> CompletionContinuation {
        guard live.hasPrefix(original) else { return .diverged }
        let typed = String(live.dropFirst(original.count))
        let words = typed.split(whereSeparator: \.isWhitespace)
        let endsSentence = typed.contains { ".!?。！？\n".contains($0) } && !words.isEmpty
        let spacelessLength = typed.filter { SuggestionWords.isSpaceless($0) }.count
        guard words.count >= 5 || endsSentence || spacelessLength >= 40 else { return .waiting }
        return .complete(typed)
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
