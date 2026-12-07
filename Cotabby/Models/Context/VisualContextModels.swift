import Foundation

/// File overview:
/// Shared value types for screenshot-derived prompt augmentation, kept outside
/// `SuggestionCoordinator` so the visual-context pipeline has its own explicit vocabulary. The
/// session lifecycle itself is `VisualContextSessionPhase`.

/// Tunables for converting a focused-input screenshot into OCR text for prompt injection.
/// These values are intentionally separate from `SuggestionConfiguration` because they govern
/// screenshot capture and OCR, not normal text completion behavior.
nonisolated struct VisualContextConfiguration: Equatable, Sendable {
    let snapshotDimension: Int
    let maxImageDimension: Int
    let minRecognizedCharacterCount: Int
    let maxRecognizedCharacters: Int
    let maxSummaryCharacters: Int
    var capturesEntireWindow = false

    /// Larger context stays on-device. The endpoint profile deliberately retains the shipped
    /// crop and limits; choosing a network backend is not consent to send a wider screenshot.
    /// The local profile reads the window at full Retina size. Shrinking a 3200-pixel capture to
    /// 2400 lost 13% of the words Vision read at full size (40 stored captures) and saved no time,
    /// and small text such as a popover's quote came out garbled ("full-prompt" read as "tull
    /// prompi").
    ///
    /// The excerpt keeps the 2,000 characters nearest the field. The model draws on screen text
    /// almost only for words near the field: on real typed fields, 2,000 saved as many
    /// keystrokes as 4,000 on Qwen3.5 2B and Gemma 4 E4B (1,000 lost about 0.3 points), and the
    /// prompt is about half as long, so a prompt reread after a screen change takes about 150 ms
    /// less on an M4 Max.
    static let local = VisualContextConfiguration(
        snapshotDimension: 700,
        maxImageDimension: 4096,
        minRecognizedCharacterCount: 12,
        maxRecognizedCharacters: 12000,
        maxSummaryCharacters: 2000,
        capturesEntireWindow: true
    )

    static func forEngine(_ engine: SuggestionEngineKind) -> Self {
        engine == .openAICompatible ? .default : .local
    }

    static let `default` = VisualContextConfiguration(
        // Capture a wider field-centered area so OCR can see nearby labels and conversation turns.
        snapshotDimension: 700,
        // Vision's accurate mode benefits from more pixels, but OCR cost scales with pixel area
        // and a Retina capture of the 700pt strip arrives well above this cap either way. 1200
        // keeps typical 11-13pt UI text comfortably above Vision's recognition floor (the strip
        // is ~1000pt wide, so this is ~1.2 px/pt) while cutting the Vision workload ~44% versus
        // the previous 1600 cap.
        maxImageDimension: 1200,
        minRecognizedCharacterCount: 12,
        // Cleanup needs enough raw OCR to retain the task, filenames, and nearby messages.
        maxRecognizedCharacters: 5000,
        // The final prompt stays independently bounded after OCR cleanup.
        maxSummaryCharacters: 1500
    )
}

/// High-level lifecycle for screenshot-derived prompt context, derived from
/// `VisualContextSessionPhase` and published so the menu can surface useful progress without
/// dumping low-level OCR or capture internals into the UI.
nonisolated enum VisualContextStatus: Equatable, Sendable {
    case idle
    case capturing
    case extractingText
    case ready
    case unavailable(String)
    case failed(String)
}

/// The final visual-context excerpt eventually injected into the completion prompt.
/// This is bounded, normalized OCR text. The visual-context path intentionally does not run a
/// second model summarizer because that would add latency and could invent context.
nonisolated struct VisualContextExcerpt: Equatable, Sendable {
    let text: String
}
