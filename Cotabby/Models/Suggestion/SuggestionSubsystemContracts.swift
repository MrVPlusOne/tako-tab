import Combine
import CoreGraphics
import Foundation

/// File overview:
/// Defines the behavior-shaped contracts that `SuggestionCoordinator` depends on.
///
/// These protocols are intentionally narrow. The goal is not "abstract everything"; the goal is
/// to describe the coordinator's collaborators by the capabilities it actually needs:
/// permission reads, focus snapshots, input events, suggestion generation, text insertion, and
/// legacy visual-context lifecycle callbacks.
///
/// This is a high-leverage maintainability move because `SuggestionCoordinator` is the app's
/// largest orchestration type. Depending on contracts instead of concrete classes makes the data
/// flow easier to understand today and gives a natural seam for tests later without changing
/// runtime behavior now.
@MainActor
protocol SuggestionPermissionProviding: AnyObject {
    var accessibilityGranted: Bool { get }
    var screenRecordingGranted: Bool { get }
    var accessibilityGrantedPublisher: AnyPublisher<Bool, Never> { get }
    var screenRecordingGrantedPublisher: AnyPublisher<Bool, Never> { get }
}

/// Supplies the initial Low Power Mode value separately from its changes-only stream.
@MainActor
protocol SuggestionLowPowerModeProviding: AnyObject {
    var isLowPowerModeEnabled: Bool { get }
    var lowPowerModeChanges: AnyPublisher<Bool, Never> { get }
}

@MainActor
protocol SuggestionFocusProviding: AnyObject {
    var snapshot: FocusSnapshot { get }
    var snapshotPublisher: AnyPublisher<FocusSnapshot, Never> { get }
    /// Milliseconds since the provider last completed a full AX capture, or `nil` when unknown.
    /// Each capture is a synchronous multi-IPC Accessibility walk, so hot-path consumers use this
    /// to skip a redundant capture that another caller performed moments earlier.
    var millisecondsSinceLastCapture: Int? { get }

    func refreshNow()

    /// Hint that Cotabby just mutated the focused field itself (synthetic insert or replace), so
    /// provider-side caches built from pre-mutation reads must not serve the next capture.
    /// Providers without such caches use the default no-op.
    func invalidateTransientCaretCaches()
}

extension SuggestionFocusProviding {
    /// Conservative default: age unknown, so `refreshIfStale` always refreshes. Production
    /// providers report a real age; test fakes can ignore freshness entirely.
    var millisecondsSinceLastCapture: Int? { nil }

    /// Default: nothing cached, nothing to invalidate.
    func invalidateTransientCaretCaches() {}

    /// Refreshes only when the last capture is older than `maxAgeMilliseconds`. The suggestion
    /// pipeline performs several captures per keystroke (host-publish poll, post-debounce check,
    /// result apply); when two of those land within one debounce window the second read cannot
    /// observe anything the first missed, so paying another synchronous AX walk buys nothing.
    func refreshIfStale(maxAgeMilliseconds: Int) {
        if let age = millisecondsSinceLastCapture, age <= maxAgeMilliseconds {
            return
        }

        refreshNow()
    }
}

@MainActor
protocol SuggestionInputMonitoring: AnyObject {
    var onEvent: ((CapturedInputEvent) -> Bool)? { get set }
    var onSuppressedSyntheticInput: (() -> Void)? { get set }

    /// Fail-open preflight for the active accept tap. The tap only routes a matching key into the
    /// coordinator when this closure returns `true` at event time. The coordinator still performs
    /// full session validation before the tap consumes the original key.
    var shouldConsumeAcceptKeyProvider: @MainActor @Sendable () -> Bool { get set }

    /// Drives the lifecycle of the active accept-key tap. The coordinator turns this on while
    /// a suggestion overlay is visible and off otherwise, so Cotabby only sits in the synchronous
    /// keystroke path during the brief windows it actually needs to consume the accept key.
    func setAcceptInterceptionActive(_ active: Bool)
}

/// Read-only access to the user's typing history for the suggestion pipeline.
///
/// Both answers are empty for the endpoint engine: history stays on this Mac, so it may only shape
/// requests handled by the in-process model. Implementations also return
/// nothing while the user has history turned off, so callers never need to check settings.
@MainActor
protocol SuggestionHistoryProviding: AnyObject {
    /// Short passages of the user's past writing that resemble the current field, best first.
    func historyExamples(for context: FocusedInputContext, engine: SuggestionEngineKind) -> [String]
    /// Exact text to insert when history is confident how the current phrase ends, else nil.
    func phraseContinuation(for request: SuggestionRequest, engine: SuggestionEngineKind) -> String?
}

@MainActor
protocol SuggestionGenerating: AnyObject {
    func generateSuggestion(for request: SuggestionRequest) async throws -> SuggestionResult
    /// Streaming variant: `onPartial` receives cumulative, already-normalized partial results on
    /// the main actor while the engine decodes, so ghost text can render after the first words
    /// instead of waiting for the full completion. The returned result remains the authoritative
    /// final answer; partials are best-effort hints the renderer may coalesce or drop. Engines
    /// that cannot stream rely on the default, which degrades to the single-shot path.
    func generateSuggestion(
        for request: SuggestionRequest,
        onPartial: (@MainActor (SuggestionResult) -> Void)?
    ) async throws -> SuggestionResult
    /// Clears backend-local continuation state when the focused editing context is no longer
    /// continuous. Stateless engines may implement this as a no-op.
    func resetCachedGenerationContext() async
    /// Best-effort warmup hook the coordinator calls after focus arrives on an editable surface.
    /// The llama engine prefills the new field's prompt KV (a focus change destroys the previous field's native sequence, so without
    /// this the first suggestion in every field pays the full cold prompt decode). Failures are
    /// intentionally swallowed by implementations because prewarming is opportunistic.
    func prewarm(for request: SuggestionRequest) async
    /// Decodes up to `maxTokens` more tokens of a suggestion from the model's own last token, for a
    /// refill (see `SuggestionContinuation`). The result's `text` is only what the refill adds.
    /// Nil when the engine cannot continue or the added text would not extend the suggestion.
    /// Deliberately without a default: a wrapper that forgot to forward it dropped every refill.
    func continueSuggestion(_ continuation: SuggestionContinuation, maxTokens: Int) async -> SuggestionResult?
    /// A suggestion consistent with the keys a Chinese input method is composing
    /// (`LlamaRuntimeCore.pinyinSuggestion`), from the prompt `request` renders. Nil when no reading
    /// is consistent, or the engine cannot constrain its output (the endpoint).
    /// Without a default for the same reason as `continueSuggestion`: the history wrapper's missing
    /// forward once answered nil for every composition.
    func pinyinSuggestion(for request: SuggestionRequest, keys: String, scheme: PinyinScheme) async throws
        -> PinyinSuggestionOutput?
}

extension SuggestionGenerating {
    func prewarm(for request: SuggestionRequest) async {}

    func generateSuggestion(
        for request: SuggestionRequest,
        onPartial: (@MainActor (SuggestionResult) -> Void)?
    ) async throws -> SuggestionResult {
        try await generateSuggestion(for: request)
    }
}

/// Behavior-shaped view of the llama runtime that `LlamaSuggestionEngine` depends on: generate,
/// prefill, and drop the native KV cache. Extracted so the engine's failure handling — in
/// particular the invariant that a *cancelled* generation must NOT reset the cache, because
/// resetting it on every superseded keystroke forces each keystroke to re-decode the whole prompt —
/// can be unit-tested against a fake runtime instead of loading a real model.
/// `LlamaRuntimeManager` is the production conformer.
@MainActor
protocol LlamaRuntimeGenerating: AnyObject {
    /// `onPartialRawText`, when non-nil, receives the cumulative raw completion and the tokens
    /// decoded so far after each sampled token, called from the decode thread (hence `@Sendable`);
    /// callers own hopping to their actor.
    /// The returned output's text is still the authoritative final completion, and its confidence
    /// fields describe the whole generation (partials are pre-gate by nature).
    func generate(
        prompt: String,
        options: LlamaGenerationOptions,
        onPartialRawText: (@Sendable (String, [GenerationTrace.Token]) -> Void)?
    ) async throws -> LlamaGenerationOutput
    func resetPromptCache()
    /// Decodes `prompt` into the native prompt cache without sampling any tokens, so the next
    /// `generate` whose prompt extends this one only decodes the typed delta. Best-effort warmup:
    /// callers treat failures as "no cache primed", never as a user-facing error.
    func prefill(prompt: String, options: LlamaGenerationOptions) async throws
    /// Keeps decoding after a generation that ran to its budget (`LlamaRuntimeManager`).
    func continueGeneration(_ continuation: GenerationContinuation, options: LlamaGenerationOptions) async throws
        -> LlamaGenerationOutput?
    func pinyinSuggestion(
        prompt: String, keys: String, scheme: PinyinScheme, healsPromptEnd: Bool, options: LlamaGenerationOptions
    ) async throws -> PinyinSuggestionOutput?
}

extension LlamaRuntimeGenerating {
    func continueGeneration(_ continuation: GenerationContinuation, options: LlamaGenerationOptions) async throws
        -> LlamaGenerationOutput? { nil }
    func pinyinSuggestion(
        prompt: String, keys: String, scheme: PinyinScheme, healsPromptEnd: Bool, options: LlamaGenerationOptions
    ) async throws -> PinyinSuggestionOutput? { nil }
}

@MainActor
protocol SuggestionSettingsProviding: AnyObject {
    var snapshot: SuggestionSettingsSnapshot { get }
    var snapshotPublisher: AnyPublisher<SuggestionSettingsSnapshot, Never> { get }
}

/// A short-lived range in the focused editor. Preparing it reads the spelling; only an actual
/// acceptance selects it. Both closures check the original AX element and the live range again.
@MainActor
struct PinyinTextSelection {
    let spelling: String
    let select: () -> Bool
    let isSelected: () -> Bool
}

@MainActor
protocol SuggestionInserting: AnyObject {
    var lastErrorMessage: String? { get }

    func insert(_ suggestion: String) -> Bool
    /// Whether this host exposes the Paste action needed after clearing a composition. A bare
    /// synthetic Cmd-V can be ignored without any error and cannot justify sending Escape.
    func supportsCompositionPaste(in processIdentifier: Int32) -> Bool
    func preparePinyinSelection(_ spelling: String, in field: FocusedInputSnapshot) -> PinyinTextSelection?
    /// Presses Escape once, tagged as Cotabby's own event, to make the input method drop the keys it
    /// is composing (before a pinyin suggestion replaces them). False when no event could be made.
    func cancelInputMethodComposition() -> Bool
    /// Space lets the IME commit its own highlighted candidate and close its session in the host.
    func commitInputMethodCandidate() -> Bool
    /// Inserts `text` only through the paste path, never by a synthetic keystroke, which an input
    /// method would take as more keys to compose.
    func pasteOnly(_ text: String, into processIdentifier: Int32, while valid: () -> Bool) -> Bool
}

extension SuggestionInserting {
    func cancelInputMethodComposition() -> Bool { false }
    func pasteOnly(_ text: String, into processIdentifier: Int32, while valid: () -> Bool) -> Bool { false }
}

@MainActor
protocol SuggestionOverlayControlling: AnyObject {
    var state: OverlayState { get }
    var onStateChange: ((OverlayState) -> Void)? { get set }

    /// Text the last `showSuggestion` call asked for but that the controller is still holding off
    /// screen (waiting for a pixel caret read, or for a host caret that lags its published text).
    /// `state` is not updated until the held present lands, so it keeps describing the previous
    /// presentation; acceptance consults this to tell "our own present is in flight" apart from a
    /// genuinely stale ghost. Nil whenever nothing is held.
    var heldPresentationText: String? { get }

    func showSuggestion(_ text: String, geometry: SuggestionOverlayGeometry)
    func hide(reason: String)

    /// Advances a visible single-line inline ghost to `remainingText` by sliding the panel right
    /// by the caret's travel for `insertedText` (the text that just landed in the host, whether
    /// Cotabby typed it or the user did). The slide reads the held overlay state, never a fresh AX
    /// caret, so it cannot jitter against AX noise. Returns `false` when the controller cannot
    /// safely slide (hidden, mirror mode, RTL, multi-line, or nothing rendered to measure
    /// against); callers then fall back to a caret-anchored present.
    func advanceInline(to remainingText: String, insertedText: String) -> Bool

    /// Called once a Tab accept of `acceptedText` was inserted, before the ghost advances past it
    /// or hides: plays the Tab-accept sparks over that word as the ghost draws it now, when the
    /// setting is on. The sparks fly a runloop hop later, so this never delays the accept.
    func celebrateAccept(of acceptedText: String)

    /// Called when generation starts for `context`, so the controller can do the slow parts of an
    /// inline presentation (measuring the host's painted baseline) before the suggestion arrives.
    func prepareInlinePresentation(for context: FocusedInputContext)
}

extension SuggestionOverlayControlling {
    /// Default: presentations are applied synchronously, so nothing is ever held.
    var heldPresentationText: String? { nil }

    /// Default: not supported, so conformers that do not render an inline panel (e.g. test doubles)
    /// transparently fall back to the caret-anchored present path.
    func advanceInline(to remainingText: String, insertedText: String) -> Bool { false }

    /// Default: nothing to celebrate over, for conformers without an inline panel.
    func celebrateAccept(of acceptedText: String) {}

    /// Default: nothing to prepare.
    func prepareInlinePresentation(for context: FocusedInputContext) {}
}

@MainActor
protocol VisualContextCoordinating: AnyObject {
    var status: VisualContextStatus { get }
    var latestExcerpt: String? { get }
    var onStateChange: ((VisualContextStatus, String?) -> Void)? { get set }
    var onInjectedContextReady: ((FocusedInputIdentity) -> Void)? { get set }
    /// Rechecks live eligibility and focus before each background capture, without owning AX.
    var refreshContextProvider: (() -> FocusedInputSnapshot?)? { get set }

    func startSessionIfNeeded(for snapshotContext: FocusedInputSnapshot, configuration: VisualContextConfiguration)
    func cancel()
    func excerpt(for context: FocusedInputContext) -> String?
}

/// What the model-status mark says while no ghost is on screen.
enum GenerationStatus: Equatable {
    /// A suggestion is being generated: keep waiting if you want one.
    case thinking
    /// Generation finished and found nothing it was sure enough to show: keep typing.
    case noSuggestion
}

/// Shows a small mark beside the focused field so the user can tell "still thinking" from
/// "finished, nothing to suggest". Without it both look the same: an empty field.
@MainActor
protocol SuggestionStatusIndicating: AnyObject {
    func show(_ status: GenerationStatus, in context: FocusedInputSnapshot)
    func hide()
}

/// Receives each finished suggestion request, and what the user accepted, for the completion log
/// (`CompletionLogRecorder`).
@MainActor
protocol SuggestionCompletionLogging: AnyObject {
    /// `shown` is the session the result put on screen (nil when nothing was shown); it may start a
    /// few typed letters past the request's caret.
    func record(_ request: SuggestionRequest, result: SuggestionResult, shown: ActiveSuggestionSession?, hiddenReason: String?)
    func recordPinyin(
        _ request: SuggestionRequest, result: SuggestionResult, search: CompletionRecord.Pinyin, hiddenReason: String?
    ) -> String?
    func showPinyinRecord(_ id: String, text: String, nextTab: String)
    func endPinyinRecord(_ id: String, context: FocusedInputContext, accepted: String?, reason: String)
    func noteAccepted(_ text: String, from session: ActiveSuggestionSession)
    func noteHidden(_ reason: String)
    /// A refill of the latest suggestion's buffer: what it added (nil when it could not continue
    /// it) and how long it took.
    func noteRefill(added text: String?, latency: TimeInterval?, resumedInPlace: Bool)
    /// The ghost now shows `session`, perhaps further along it than before.
    func noteDisplayed(_ session: ActiveSuggestionSession)
}
