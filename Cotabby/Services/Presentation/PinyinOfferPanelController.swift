import AppKit

/// File overview:
/// The small card that shows a pinyin suggestion above the caret while the writer composes in a
/// Chinese input method (`SuggestionCoordinator+Pinyin`).
///
/// It is its own panel, not the ghost or the card `OverlayController` draws, because during a
/// composition the field shows the input method's letters at the caret and its candidate list opens
/// below it: a ghost there would read as `vswf中文…`, and a card below the caret would cover the
/// candidates. So the card sits just above the line where the composition started, with a Tab hint.
/// Display-only (it ignores the mouse and never takes focus), owned by the coordinator for the app's
/// lifetime.
@MainActor
protocol PinyinOfferPresenting: AnyObject {
    func show(_ text: String, accepting chunk: String, above caretRect: CGRect)
    func hide()
}

@MainActor
final class PinyinOfferPanelController: PinyinOfferPresenting {
    private let panel = NonActivatingPanel.makeDisplayOnly()
    private let label = NSTextField(labelWithString: "")
    private let hint = NSTextField(labelWithString: "Tab")
    private let background = NSVisualEffectView()

    init() {
        background.material = .popover
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 7
        background.layer?.masksToBounds = true
        label.font = .systemFont(ofSize: 15)
        label.textColor = .labelColor
        label.setAccessibilityIdentifier("PinyinCompletion")
        label.lineBreakMode = .byTruncatingTail
        hint.font = .systemFont(ofSize: 11, weight: .medium)
        hint.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [label, hint])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 9, bottom: 4, right: 9)
        stack.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            stack.topAnchor.constraint(equalTo: background.topAnchor),
            stack.bottomAnchor.constraint(equalTo: background.bottomAnchor)
        ])
        panel.contentView = background
    }

    /// Shows `text` just above `caretRect` (AppKit screen coordinates), kept on the caret's screen.
    func show(_ text: String, accepting chunk: String, above caretRect: CGRect) {
        // A single text run keeps kerning and truncation identical across the underline boundary,
        // like the general popover. Accessibility conveys the same next-Tab range in the key hint.
        let color = NSColor.labelColor
        let styled = NSMutableAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 15), .foregroundColor: color
        ])
        if let range = NextTabUnit.underlineRange(of: chunk) {
            styled.addAttributes([.underlineStyle: NSUnderlineStyle.single.rawValue,
                                  .underlineColor: color.withAlphaComponent(NextTabUnit.underlineOpacity)], range: range)
        }
        label.attributedStringValue = styled
        hint.setAccessibilityHelp("Accept " + chunk)
        background.layoutSubtreeIfNeeded()
        var size = background.fittingSize
        size.width = min(size.width, 520)
        var origin = CGPoint(x: caretRect.minX - 9, y: caretRect.maxY + 4)
        if let screen = NSScreen.overlayScreen(for: caretRect) {
            let visible = screen.visibleFrame
            origin.x = min(max(origin.x, visible.minX + 4), visible.maxX - size.width - 4)
            // No room above (the caret is at the top of the screen): fall back to just below it.
            if origin.y + size.height > visible.maxY {
                origin.y = caretRect.minY - size.height - 4
            }
        }
        panel.setFrame(CGRect(origin: origin, size: size).integral, display: true)
        panel.orderFrontRegardless()
    }

    func hide() {
        panel.orderOut(nil)
    }
}
