import AppKit
import CoreGraphics
import Foundation

/// Pure layout math for the mirror-overlay rendering mode.
///
/// Mirror mode is reached when the host's caret geometry is not precise enough for inline text.
/// The card can still use the caret's vertical line box: estimated single-line fallbacks deliberately
/// center that box inside the field chrome, while multiline/full-frame fallbacks keep its bottom edge
/// aligned with the field. This lets the popup follow the visible text without claiming enough
/// precision to draw glyphs inline.
///
/// Layout decisions live here as a pure value type so `OverlayController` can stay focused on
/// AppKit window plumbing and the rules below stay easy to test without spinning up SwiftUI.
struct MirrorOverlayLayout: Equatable {
    /// Final panel frame in screen coordinates. The caller passes this directly to `NSPanel.setFrame`.
    let panelFrame: CGRect

    /// The face the card draws in, the user's bold and italic applied: the host's own face when the
    /// caller resolved it (a trusted caret), so the repeated text before the caret sits under the
    /// host's letters, else the system face at a fixed size. The caret-derived size of the inline
    /// ghost is not used on its own: an estimated caret's height is often why the card is up.
    let font: NSFont

    var fontSize: CGFloat { font.pointSize }

    /// The end of the caret's line repeated before the suggestion, ellipsis included, so the card
    /// shows what the suggestion continues (`caretContext(before:)`); empty when there is none or
    /// the card cannot sit under it.
    let caretContext: String

    /// The suggestion to render. Whitespace collapsed for single-line display.
    let suggestionText: String

    /// The leading run of `suggestionText` that the next accept-word keypress will insert, which the
    /// card underlines like the inline ghost does. Always a prefix of `suggestionText` (empty when
    /// there is nothing to mark) so the renderer can split safely on its length.
    let highlightedPrefix: String

    /// Reading direction of the host text. `MirrorOverlayView` flips its layout direction from it,
    /// so the keycap lands on the leading side of the suggestion the way an RTL reader expects.
    let isRightToLeft: Bool

    /// The user's bold/italic suggestion style (Settings → Appearance), already applied to `font`:
    /// the card's width is measured in the styled face, and a bold suggestion measured as regular
    /// would be cut short by the trailing ellipsis.
    let isBold: Bool
    let isItalic: Bool

    private enum Metrics {
        /// Fixed font size for the suggestion in the card. Sized for legibility at typical viewing
        /// distance, not to match the host editor (mirror is explicitly a preview, not a forgery).
        static let fontSize: CGFloat = 13
        /// Hard legibility floor after the user's size multiplier.
        static let absoluteMinimumFontSize = GhostFontSizeLimits.absoluteMinimumPointSize

        /// Tight visual gap between the bottom of the input field (or caret rect) and the top of
        /// the card. The card already has a distinct backdrop, so it does not need a full text-row
        /// buffer to read as separate UI.
        static let anchorGap: CGFloat = 1

        /// Internal padding inside the card around the text + keycap row. Must stay in lockstep with
        /// the `.padding` on `MirrorOverlayView`, since the card fills this computed panel frame.
        static let horizontalPadding: CGFloat = 10
        static let verticalPadding: CGFloat = 4

        /// Most of the caret's line the card repeats: two words, or six characters of a script
        /// written without spaces. Enough to see what the suggestion continues without turning the
        /// card into a second copy of the line.
        static let contextWords = 2
        static let contextSpacelessCharacters = 6
        static let contextMaximumCharacters = 24

        /// Estimated keycap pill width (matches GhostKeycap's roughly 28pt label + spacing). Used to
        /// reserve room for the acceptance hint when computing card width.
        static let keycapReservation: CGFloat = 36

        /// Width budget cap. The card hugs short suggestions instead of imposing a minimum text
        /// width, while long completions clamp to a comfortable reading width and SwiftUI supplies
        /// the trailing ellipsis.
        static let maxCardWidth: CGFloat = 520

        /// Distance the card must keep from screen edges so it never clips against the menu bar or
        /// dock. The visibleFrame already excludes those, but a small inset still looks more
        /// intentional than touching the edge.
        static let screenMargin: CGFloat = 12
    }

    /// Computes the layout for one presentation.
    ///
    /// The caret line is the preferred vertical anchor. AXFrame-only multiline and degenerate
    /// fallbacks share the field's bottom edge, so they naturally retain the conservative field
    /// anchor. `visibleFrame` is the target screen's visible region and keeps the card on-screen.
    static func make(
        suggestion: String,
        geometry: SuggestionOverlayGeometry,
        visibleFrame: CGRect,
        showsAcceptanceHint: Bool,
        sizeMultiplier: CGFloat = 1,
        hostFontSize: CGFloat? = nil,
        hostFont: NSFont? = nil,
        isBold: Bool = false,
        isItalic: Bool = false,
        reason: CompletionRenderMode.MirrorReason
    ) -> MirrorOverlayLayout {
        let normalizedSuggestion = normalizedDisplayText(suggestion)
        let highlightedPrefix = highlightedAcceptancePrefix(in: normalizedSuggestion)
        // The repeated text needs the card's text to start at the caret on the caret's own line, so
        // a card centered under the field, or a right-to-left line, shows the suggestion alone.
        let caretContext = geometry.caretRect.describesCaretLine && !geometry.isRightToLeft
            ? caretContext(before: (geometry.lineTextBeforeCaret ?? "") + geometry.pendingInsertion)
            : ""
        // Mirror mode's font is fixed (the caret height is untrustworthy here), but the user's
        // "Ghost Text Size" knob still scales it so suggestions stay one consistent size across both
        // display modes. The shared legibility floor guards a low multiplier; the keycap pill keeps
        // its own fixed size, so its width reservation below is intentionally left unscaled.
        // With Match Original Text Size on, the host's reported size replaces the fixed one (the
        // caret height is what is untrustworthy here, not a size the host states outright).
        // A resolved host face already carries the multiplier and the user's size limits.
        let baseFontSize = hostFontSize.flatMap { $0 > 0 && $0.isFinite ? $0 : nil } ?? Metrics.fontSize
        let scaledFontSize = max(Metrics.absoluteMinimumFontSize, baseFontSize * sizeMultiplier)
        let font = GhostFontStyler.styled(
            hostFont ?? NSFont.systemFont(ofSize: scaledFontSize), bold: isBold, italic: isItalic
        )
        let contextWidth = measuredWidth(of: caretContext, font: font)
        let measuredTextWidth = contextWidth + measuredWidth(of: normalizedSuggestion, font: font)
        let keycapReservation = showsAcceptanceHint ? Metrics.keycapReservation : 0

        // Reserve the keycap on top of the measured text width so the panel follows the actual
        // suggestion rather than carrying empty space from an arbitrary minimum card width.
        let textBudget = max(0, Metrics.maxCardWidth - keycapReservation)
        let textContentWidth = min(textBudget, measuredTextWidth)
        let contentWidth = textContentWidth + keycapReservation
        let cardWidth = contentWidth + (Metrics.horizontalPadding * 2)
        let cardHeight = ceil(font.pointSize * 1.6) + (Metrics.verticalPadding * 2)

        // An uncalibrated line is the one anchor no reason may trust: the popup reason only says why
        // the card is up ("Always Popup" shows it for a layout-estimated caret too), not how good
        // the caret is. Below the field the card cannot cover the text the guessed line may sit on.
        let fieldToStayOutsideOf = uncalibratedEstimateField(geometry: geometry, reason: reason)
        let anchorTopY = fieldToStayOutsideOf.map { $0.minY - Metrics.anchorGap }
            ?? computeAnchorTopY(geometry: geometry)
        // The repeated text reaches back left of the caret, under the text it repeats.
        var originX = computeAnchorOriginX(geometry: geometry, cardWidth: cardWidth) - contextWidth
        // Card sits BELOW the field/caret. AppKit screen coordinates are bottom-up, so subtracting
        // the card height from the anchor's bottom edge places the card just under the anchor line.
        var originY = anchorTopY - cardHeight

        // Clamp to the visible frame so the card never disappears off-screen for hosts near edges.
        let minX = visibleFrame.minX + Metrics.screenMargin
        let maxX = visibleFrame.maxX - Metrics.screenMargin - cardWidth
        if maxX >= minX {
            originX = min(max(originX, minX), maxX)
        } else {
            originX = minX
        }

        let minY = visibleFrame.minY + Metrics.screenMargin
        let maxY = visibleFrame.maxY - Metrics.screenMargin - cardHeight
        if maxY < minY {
            originY = minY
        } else if let field = fieldToStayOutsideOf {
            originY = originYOutside(field: field, cardHeight: cardHeight, minY: minY, maxY: maxY)
        } else {
            originY = min(max(originY, minY), maxY)
        }

        let panelFrame = CGRect(
            x: originX,
            y: originY,
            width: cardWidth,
            height: cardHeight
        ).integral

        return MirrorOverlayLayout(
            panelFrame: panelFrame,
            font: font,
            caretContext: caretContext,
            suggestionText: normalizedSuggestion,
            highlightedPrefix: highlightedPrefix,
            isRightToLeft: geometry.isRightToLeft,
            isBold: isBold,
            isItalic: isItalic
        )
    }

    /// The Y coordinate the card sits *under*. In AppKit's bottom-up coordinate system this is the
    /// bottom edge of the anchor minus the gap.
    ///
    /// The anchor is the caret's line whatever put the card up. Where the caret is trustworthy (the
    /// user pinned the card, or the caret is mid-line) the card tracks the cursor like the inline
    /// ghost does, instead of floating below the whole field. Where it is an estimate, its line box
    /// is still the best anchor: `AXTextGeometryResolver.estimatedCaretRect` centers a single-line
    /// field's box in the field chrome, which keeps an omnibox card from dropping a text row too
    /// low, and gives multiline or full-frame fallbacks a box whose bottom is the field's own, so
    /// they keep the conservative field-bottom placement. The caret rect already describes the full
    /// line box, so no further line-height offset is added. An uncalibrated estimate never reaches
    /// here: `uncalibratedEstimateField` anchors it under the field instead.
    private static func computeAnchorTopY(geometry: SuggestionOverlayGeometry) -> CGFloat {
        anchorRect(for: geometry).minY - Metrics.anchorGap
    }

    /// The caret's line when it has one (see `CGRect.describesCaretLine`), else the field, else the
    /// caret rect as published: with no field frame either, it is the only position there is.
    private static func anchorRect(for geometry: SuggestionOverlayGeometry) -> CGRect {
        if geometry.caretRect.describesCaretLine {
            return geometry.caretRect
        }
        if let inputFrame = geometry.inputFrameRect?.standardized, !inputFrame.isEmpty {
            return inputFrame
        }
        return geometry.caretRect
    }

    /// The field the card must stay outside of, when the caret is a layout estimate whose line Y
    /// was never measured. That Y is the estimator's default inset, and the host's real line can
    /// sit below it: a Claude desktop textarea with 20pt of padding drew its text 12pt under the
    /// guess, and a card under the guess covered that text. Outside the field the card cannot
    /// cover any of it, and it keeps the caret's x.
    ///
    /// Gated on the caret being a layout estimate (the quality, or the reason that reports it)
    /// rather than on the reason alone, because `.alwaysMirror` reports `.userPreference` whatever
    /// the caret quality. Trusted carets measured their own line and
    /// never qualify. Nil without a usable field frame: then the caret line is the only anchor.
    private static func uncalibratedEstimateField(
        geometry: SuggestionOverlayGeometry,
        reason: CompletionRenderMode.MirrorReason
    ) -> CGRect? {
        guard geometry.isCaretLineVerticallyUncalibrated,
              geometry.caretQuality == .layoutEstimated || reason == .caretLayoutEstimated,
              let inputFrame = geometry.inputFrameRect?.standardized, !inputFrame.isEmpty else {
            return nil
        }
        return inputFrame
    }

    /// Clamps the card onto the screen without moving it back over `field`. The plain clamp would
    /// lift a below-the-field card into a field that ends near the screen's bottom, right over the
    /// text it was moved off, so the card goes above the field when below does not fit. When
    /// neither side fits (a field nearly as tall as the screen), some overlap is unavoidable, and
    /// the card is pinned to the side that covers less of the field; below wins a tie, matching
    /// where the card sits whenever it fits.
    private static func originYOutside(
        field: CGRect,
        cardHeight: CGFloat,
        minY: CGFloat,
        maxY: CGFloat
    ) -> CGFloat {
        let below = field.minY - Metrics.anchorGap - cardHeight
        if below >= minY {
            return min(below, maxY)
        }
        let above = field.maxY + Metrics.anchorGap
        if above <= maxY {
            return max(above, minY)
        }
        let overlapPinnedBelow = (minY + cardHeight) - field.minY
        let overlapPinnedAbove = field.maxY - maxY
        return overlapPinnedBelow <= overlapPinnedAbove ? minY : maxY
    }

    /// Places the card so the suggestion's first letter sits under the insertion point, the card
    /// padding reaching back past it: the suggestion reads as continuing from the caret, one line
    /// down. The insertion point is the caret rect's leading edge (`minX`), the convention the inline
    /// ghost's pen follows; a 2pt caret box's trailing edge put the text two points late, and the
    /// padding ten more. For RTL text the suggestion's first letter is its rightmost, so the card's
    /// text ends at the caret instead. A caret with no line falls back to centering the card
    /// beneath the field.
    private static func computeAnchorOriginX(
        geometry: SuggestionOverlayGeometry,
        cardWidth: CGFloat
    ) -> CGFloat {
        if !geometry.caretRect.describesCaretLine,
           let inputFrame = geometry.inputFrameRect?.standardized, !inputFrame.isEmpty {
            return inputFrame.midX - (cardWidth / 2)
        }
        return geometry.isRightToLeft
            ? geometry.caretRect.minX + Metrics.horizontalPadding - cardWidth
            : geometry.caretRect.minX - Metrics.horizontalPadding
    }

    /// The leading run of `suggestionText` the accept-word key will insert next, reused from the real
    /// acceptance chunker (`SuggestionUnits.next(in:)`) so the highlight matches
    /// exactly what one Tab takes, punctuation rule included. Guarded to be a prefix of
    /// `suggestionText` so the renderer's split-by-length is always safe; returns "" otherwise.
    static func highlightedAcceptancePrefix(in suggestionText: String) -> String {
        let chunk = SuggestionUnits.next(in: suggestionText)
        return suggestionText.hasPrefix(chunk) ? chunk : ""
    }

    /// The end of the caret's line the card repeats before the suggestion: the word being typed and
    /// the one before it (whatever space follows them included), or for text written without
    /// spaces its last few characters (up to the space or Latin word before them), behind an ellipsis when earlier text on the line is left
    /// out. A stretch longer than the cap keeps only its end. Empty when the line holds no text.
    static func caretContext(before lineText: String) -> String {
        let line = lineText.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).last ?? ""
        guard line.contains(where: { !$0.isWhitespace }) else { return "" }
        var start = line.endIndex
        if let last = line.last(where: { !$0.isWhitespace }), isSpacelessScript(last) {
            var taken = 0
            while start > line.startIndex, taken < Metrics.contextSpacelessCharacters {
                let previous = line.index(before: start)
                let character = line[previous]
                // Stop at the space or the Latin word before the run, not partway into it.
                if taken > 0, character.isWhitespace || !isSpacelessScript(character) { break }
                if !character.isWhitespace { taken += 1 }
                start = previous
            }
            // A run that starts at a comma or full stop reads better from the word after it.
            while start < line.endIndex, line[start].isPunctuation || line[start].isWhitespace,
                  line[line.index(after: start)...].contains(where: { !$0.isWhitespace && !$0.isPunctuation }) {
                start = line.index(after: start)
            }
        } else {
            for _ in 0..<Metrics.contextWords {
                while start > line.startIndex, line[line.index(before: start)].isWhitespace {
                    start = line.index(before: start)
                }
                while start > line.startIndex, !line[line.index(before: start)].isWhitespace {
                    start = line.index(before: start)
                }
            }
        }
        var context = line[start...]
        if context.count > Metrics.contextMaximumCharacters {
            context = context.suffix(Metrics.contextMaximumCharacters)
        }
        let leftOut = line[..<context.startIndex].contains { !$0.isWhitespace }
        return (leftOut ? "\u{2026}" : "") + context
    }

    /// A character of a script written without spaces, or the full-width punctuation it uses
    /// ("，", "。"), which would otherwise send a Chinese line down the two-word path.
    private static func isSpacelessScript(_ character: Character) -> Bool {
        if SuggestionUnits.isSpaceless(character) { return true }
        guard let scalar = character.unicodeScalars.first else { return false }
        return (0x3000...0x303F).contains(scalar.value) || (0xFF00...0xFFEF).contains(scalar.value)
    }

    /// Collapses internal whitespace and trims edges so the card never renders a multi-line block.
    /// Mirror mode is single-line by design — the inline ghost is what handles multi-line wrapping.
    private static func normalizedDisplayText(_ text: String) -> String {
        let collapsed = text
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        return collapsed
    }

    /// Width of `text` in the card's face, the way `MirrorOverlayView` draws it. The next-Tab
    /// underline does not change the width.
    static func measuredWidth(of text: String, font: NSFont) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        return ceil(NSAttributedString(string: text, attributes: [.font: font]).size().width)
    }
}
