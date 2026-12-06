import CoreGraphics

/// File overview:
/// The shared legibility backstop for ghost text. The ghost takes the size of the host's text, but
/// never below this.
///
/// Why this is its own type: two presentation paths size the ghost independently. The inline path
/// resolves the host's face and size from Accessibility, pixels, and caret advances
/// (`GhostFontResolver` and `HostTypefaceResolver`), while the card path uses the host's size when
/// it is known and a fixed one otherwise (`MirrorOverlayLayout`). Both must honor the same floor,
/// so the number lives in one pure, dependency-free place rather than being restated in each.
nonisolated enum GhostFontSizeLimits {
    /// Below this the ghost is unreadable on any display, whatever the host reports.
    static let absoluteMinimumPointSize: CGFloat = 9

    /// `size`, raised to the legibility backstop when it is below it.
    static func legible(_ size: CGFloat) -> CGFloat {
        max(absoluteMinimumPointSize, size)
    }
}
