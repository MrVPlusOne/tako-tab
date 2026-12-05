import AppKit
import SwiftUI

// SwiftUI content hosted by `OverlayController`'s non-activating AppKit panel.
// Keeping styling here lets the controller focus on window lifetime, positioning, and state publication.

/// Visual hint that teaches the user which key accepts the suggestion. The label tracks the user's
/// configured accept keybind, so rebinding away from Tab updates the pill instead of lying about it.
struct GhostKeycap: View {
    @Environment(\.colorScheme) var colorScheme
    let label: String

    var textColor: Color {
        GhostTextPalette.automaticTextColor(dark: colorScheme == .dark)
    }

    var bgColor: Color {
        GhostTextPalette.keycapBackgroundColor(dark: colorScheme == .dark)
    }

    var borderColor: Color {
        GhostTextPalette.keycapBorderColor(dark: colorScheme == .dark)
    }

    var body: some View {
        Text(label)
            .font(.system(size: 10, weight: .medium, design: .rounded))
            .foregroundStyle(textColor)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(bgColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(borderColor, lineWidth: 1)
            )
            .fixedSize(horizontal: true, vertical: true)
    }
}

/// Mirror-mode card. Renders the suggestion inside a Cotabby-owned backdrop anchored below the
/// focused field. Unlike the inline ghost (`GhostTextPanelView`), this view is single-line by
/// design — the whole reason mirror mode exists is that the host's caret rect is unreliable, so
/// multi-line wrapping would just compound the positioning uncertainty.
///
/// The backdrop and shadow are what make this read as a deliberate UI element instead of a stray
/// floating text label. The card does not try to pass as the host editor: it is a preview of the
/// suggestion, and looks like one.
struct MirrorOverlayView: View {
    let layout: MirrorOverlayLayout
    let customColor: Color?
    let keycapLabel: String?
    let opacity: Double
    /// When true, the suggestion replaces a typo'd word; the whole card lights up green to match the
    /// inline ghost, and the next-accept-word highlight is suppressed (the correction is one unit).
    let isCorrection: Bool

    /// The card follows the system appearance (dark card in dark mode, light card in light mode),
    /// so it can use the same colors as the host: the repeated text before the caret as solid as
    /// typed text, and the suggestion in the inline ghost's gray, as Jiayi picked (Dec 5) so gray
    /// means "suggestion" in the card as it does inline.
    @Environment(\.colorScheme) private var colorScheme

    private var isDark: Bool { colorScheme == .dark }

    /// The suggestion: the user's color or the inline ghost's gray, at the user's opacity.
    private var ghostColor: Color {
        if isCorrection {
            return GhostTextPalette.correctionColor(dark: isDark).opacity(opacity)
        }
        return (customColor ?? GhostTextPalette.automaticTextColor(dark: isDark)).opacity(opacity)
    }

    /// The repeated text before the caret, in the card's primary text color like typed text.
    private var contextColor: Color {
        isDark ? Color.white.opacity(0.95) : Color.black.opacity(0.88)
    }

    /// The card's text as one attributed run so it stays one line and truncates as a unit: the
    /// repeated text before the caret in `contextColor`, then the suggestion in the ghost color with
    /// the piece the next Tab takes underlined, as the inline ghost marks it (`NextTabUnit`).
    private var styledText: AttributedString {
        var context = AttributedString(layout.caretContext)
        context.font = cardFont
        context.foregroundColor = contextColor

        var suggestion = AttributedString(layout.suggestionText)
        suggestion.font = cardFont
        suggestion.foregroundColor = ghostColor
        // A correction replaces the whole word, so the whole run stays green and nothing is marked.
        let prefix = layout.highlightedPrefix
        if !isCorrection, !prefix.isEmpty, layout.suggestionText.hasPrefix(prefix) {
            let characters = suggestion.characters
            let end = characters.index(characters.startIndex, offsetBy: prefix.count)
            suggestion[characters.startIndex..<end].underlineStyle = Text.LineStyle(
                pattern: .solid, color: ghostColor.opacity(0.55)
            )
        }
        return context + suggestion
    }

    /// The face the layout measured, already bold or italic as the user chose.
    private var cardFont: Font {
        Font(layout.font as CTFont)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(styledText)
                .lineLimit(1)
                .truncationMode(.tail)

            if let keycapLabel {
                GhostKeycap(label: keycapLabel)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        // The panel itself is sized by MirrorOverlayLayout to the card dimensions, so the content
        // fills the panel exactly and the shared chrome paints the backdrop: dark in dark mode,
        // light in light mode, with the keycap following the same scheme.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .popupHUDChrome(followsSystemAppearance: true)
        // Right-to-left hosts get the SwiftUI environment flip so the keycap lands on the leading
        // side of the suggestion text, mirroring how RTL languages read.
        .environment(\.layoutDirection, layout.isRightToLeft ? .rightToLeft : .leftToRight)
    }
}
