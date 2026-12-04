import AppKit
import Foundation
import Logging

/// File overview:
/// Looks at the host's pixels right of the caret when Accessibility says the caret ends its line,
/// so content the host draws but does not report (Slack's emoji images, see `TrailingInkAnalyzer`)
/// sends the suggestion to the card instead of under an inline ghost.
///
/// Only web fields are probed: native text views report attachments in their text. The capture
/// runs when generation starts (`OverlayController.prepareInlinePresentation`), alongside the
/// model, so the first ghost already knows the answer and nothing waits on it; a presentation that
/// arrives first is shown inline and moved to the card if the capture then finds content. Answers
/// are cached per field and caret position, so a suggestion's many presentations share one capture.
///
/// The strip starts just right of the caret bar and is `stripWidth` wide: content right after the
/// caret is what an inline ghost covers first. Cotabby's own panel comes back black in captures, so
/// a strip the panel covers is not probed (it would read the panel as content).
@MainActor
final class TrailingContentProbe {
    enum Answer: Equatable {
        case content
        case clear
    }

    static let stripWidth: CGFloat = 48
    /// Points between the caret box and the strip, past the host's own caret bar.
    static let caretGap: CGFloat = 2

    private var answers = BoundedCache<String, Answer>(limit: 32)
    private var pending: [String: [@MainActor (Answer?) -> Void]] = [:]
    private let capture: (CGRect) async throws -> HostPixelCapture.Capture
    private let permissionCheck: () -> Bool

    nonisolated deinit {}

    init(
        capture: ((CGRect) async throws -> HostPixelCapture.Capture)? = nil,
        permissionCheck: @escaping () -> Bool = { CGPreflightScreenCaptureAccess() }
    ) {
        let pixelCapture = HostPixelCapture()
        self.capture = capture ?? { try await pixelCapture.capture($0) }
        self.permissionCheck = permissionCheck
    }

    /// The strip to look at for `geometry`, or nil when it needs no look: Accessibility already
    /// reports text after the caret (the card follows from that), the field is native, or the
    /// caret box is a guess.
    static func strip(for geometry: SuggestionOverlayGeometry) -> CGRect? {
        guard geometry.isWebContentField, geometry.isCaretAtEndOfLine, !geometry.isRightToLeft,
              geometry.caretQuality != .estimated, geometry.caretRect.height > 4 else { return nil }
        let caret = geometry.caretRect
        let fieldRight = (geometry.elementFrameRect ?? geometry.inputFrameRect)?.maxX ?? caret.maxX + stripWidth
        let left = caret.maxX + caretGap
        let right = min(left + stripWidth, fieldRight - 1)
        guard right - left >= 6 else { return nil }
        return CGRect(x: left, y: caret.minY + 1, width: right - left, height: caret.height - 2)
    }

    /// The cached answer for `geometry`; nil when it was not looked at yet (or needs no look).
    func answer(for geometry: SuggestionOverlayGeometry) -> Answer? {
        Self.strip(for: geometry).flatMap { answers[Self.key(geometry, strip: $0)] }
    }

    /// Looks at the strip unless an answer or a look is already there. `completion` gets the
    /// answer, or nil when nothing could be read (no permission, a failed capture, no strip).
    func probe(_ geometry: SuggestionOverlayGeometry, completion: @escaping @MainActor (Answer?) -> Void = { _ in }) {
        guard let strip = Self.strip(for: geometry) else { completion(nil); return }
        let key = Self.key(geometry, strip: strip)
        if let answer = answers[key] { completion(answer); return }
        if pending[key] != nil { pending[key]?.append(completion); return }
        guard permissionCheck() else { completion(nil); return }
        pending[key] = [completion]
        Task { @MainActor [weak self] in
            guard let self else { return }
            let started = Date()
            let answer: Answer?
            do {
                let captured = try await self.capture(strip)
                let hasContent = await Task.detached(priority: .userInitiated) {
                    TrailingInkAnalyzer.hasContent(captured.bitmap)
                }.value
                answer = hasContent ? .content : .clear
            } catch {
                answer = nil
            }
            if let answer { self.answers.insert(answer, for: key) }
            CotabbyLogger.suggestion.debug("Looked for content after the caret", metadata: [
                "stage": .string("trailing-content-probe"),
                "answer": .string(answer.map { "\($0)" } ?? "unreadable"),
                "ms": .stringConvertible(Int(Date().timeIntervalSince(started) * 1000))
            ])
            let waiting = self.pending.removeValue(forKey: key) ?? []
            for completion in waiting { completion(answer) }
        }
    }

    /// One field, one caret position: the same caret in the same field shows the same strip.
    private static func key(_ geometry: SuggestionOverlayGeometry, strip: CGRect) -> String {
        "\(geometry.focusedInputIdentityKey)|\(Int(strip.minX.rounded()))|\(Int(strip.minY.rounded()))|\(Int(strip.width.rounded()))"
    }
}
