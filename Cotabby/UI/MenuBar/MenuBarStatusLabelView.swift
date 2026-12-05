import SwiftUI

/// File overview:
/// Renders the tiny always-visible menu-bar label. This view stays intentionally separate from
/// the larger menu content so the menu-bar extra can stay minimal even as the panel layout evolves.
/// The accepted-word count no longer shows here (Jiayi, Dec 4: menu bar space is precious); it is
/// in Settings > Performance.
///
/// This label lives in its own view because `MenuBarExtra` does not automatically observe
/// plain properties hanging off `AppDelegate`; observing the settings model here redraws it.
struct MenuBarStatusLabelView: View {
    @ObservedObject var suggestionSettings: SuggestionSettingsModel
    /// The app the user is working in. The label is drawn as a static image, so it can only follow
    /// observed objects; state fed by `onReceive` never reaches it.
    @ObservedObject var externalApplication: ExternalApplicationModel

    var body: some View {
        HStack(spacing: 2) {
            Image("MenuBarCatIcon")
                .renderingMode(.template)
                // Match the asset's 18-point canvas so macOS uses its native 1x/2x strokes.
                .frame(width: 18, height: 18)
                .accessibilityLabel("Tako Tab")

            // One glyph in a fixed-width slot, so the icon never changes width (Jiayi, Dec 4): play
            // while Cotabby suggests in the app in front, pause while it is off there, a stop square
            // while it is paused or off everywhere. Characters, not symbol images: the status item
            // draws the label's first image and its plain text, and dropped both a second `Image`
            // and an image inside a `Text` (checked in screenshots). U+FE0E keeps the play and pause
            // characters from turning into emoji.
            Text(status.glyph)
                .font(.system(size: 9, weight: .bold))
                .frame(width: 10)
                .accessibilityLabel(status.accessibilityLabel)
        }
    }

    private enum Status {
        case suggesting, offInApp, paused, disabled

        var glyph: String {
            switch self {
            case .suggesting: "\u{25B6}\u{FE0E}"
            case .offInApp: "\u{23F8}\u{FE0E}"
            case .paused, .disabled: "\u{25A0}"
            }
        }

        /// VoiceOver tells a temporary pause from a global disable.
        var accessibilityLabel: String {
            switch self {
            case .suggesting: "Tako Tab on"
            case .offInApp: "Tako Tab off in this app"
            case .paused: "Tako Tab paused"
            case .disabled: "Tako Tab disabled"
            }
        }
    }

    /// Global disable wins over a temporary pause because it remains in effect after the pause ends.
    private var status: Status {
        if !suggestionSettings.isGloballyEnabled { return .disabled }
        if suggestionSettings.isTemporarilyPaused { return .paused }
        return isOffInCurrentApplication ? .offInApp : .suggesting
    }

    /// Off by the same rules the menu's "Suggest in" switch shows: the app is on the disabled list,
    /// or it is a terminal, where Cotabby never suggests.
    private var isOffInCurrentApplication: Bool {
        guard let bundleIdentifier = externalApplication.application?.bundleIdentifier else { return false }
        return suggestionSettings.isApplicationDisabled(bundleIdentifier: bundleIdentifier)
            || TerminalAppDetector.isTerminal(bundleIdentifier: bundleIdentifier)
    }
}
