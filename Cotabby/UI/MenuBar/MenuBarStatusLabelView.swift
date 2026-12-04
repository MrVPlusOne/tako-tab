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
                .accessibilityLabel("Cotabby")

            if suggestionSettings.isTemporarilyPaused || !suggestionSettings.isGloballyEnabled {
                Image(systemName: "pause.fill")
                    .font(.system(size: 8, weight: .bold))
                    .accessibilityLabel(inactiveAccessibilityLabel)
            } else if isOffInCurrentApplication {
                // A character, not a symbol image: the status item draws the label's first image and
                // its plain text but dropped both a second `Image` and an image inside a `Text`
                // (checked in screenshots), and it ignores opacity, so a dimmed cat showed nothing.
                Text("\u{2298}")
                    .font(.system(size: 11, weight: .semibold))
                    .accessibilityLabel("Cotabby off in this app")
            }

        }
    }

    /// Off by the same rules the menu's "Suggest in" switch shows: the app is on the disabled list,
    /// or it is a terminal, where Cotabby never suggests.
    private var isOffInCurrentApplication: Bool {
        guard let bundleIdentifier = externalApplication.application?.bundleIdentifier else { return false }
        return suggestionSettings.isApplicationDisabled(bundleIdentifier: bundleIdentifier)
            || TerminalAppDetector.isTerminal(bundleIdentifier: bundleIdentifier)
    }

    /// VoiceOver needs the persistent global disable state distinguished from a temporary pause.
    /// Global disable takes precedence when both states are present because it remains in effect
    /// after the temporary pause is cleared.
    private var inactiveAccessibilityLabel: String {
        suggestionSettings.isGloballyEnabled ? "Cotabby paused" : "Cotabby disabled"
    }
}
