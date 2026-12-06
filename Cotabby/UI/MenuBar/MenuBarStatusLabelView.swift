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
    /// Observed so the icon shows while suggestions wait on a model download.
    @ObservedObject var runtimeModel: RuntimeBootstrapModel
    @ObservedObject var modelDownloadManager: ModelDownloadManager

    var body: some View {
        // One image per state, all on the same canvas, so the status item never changes width
        // (Jiayi, Dec 4) and no second glyph sits beside the cat (Jiayi, Dec 5: it looked untidy).
        // Only the label's first image is drawn by the status item, so the state lives in that image.
        Image(status.iconName)
            .renderingMode(.template)
            // Match the asset's 18-point canvas so macOS uses its native 1x/2x strokes.
            .frame(width: 18, height: 18)
            .accessibilityLabel(status.accessibilityLabel)
    }

    private enum Status {
        case suggesting, offInApp, paused, disabled, downloadingModel

        /// Tako over the Tab key; the key's symbol tells the state.
        var iconName: String {
            switch self {
            case .suggesting: "MenuBarCatIcon"
            case .offInApp: "MenuBarCatIconOffInApp"
            case .paused, .disabled: "MenuBarCatIconPaused"
            case .downloadingModel: "MenuBarCatIconDownloading"
            }
        }

        /// VoiceOver tells a temporary pause from a global disable.
        var accessibilityLabel: String {
            switch self {
            case .suggesting: "Tako Tab on"
            case .offInApp: "Tako Tab off in this app"
            case .paused: "Tako Tab paused"
            case .disabled: "Tako Tab disabled"
            case .downloadingModel: "Tako Tab waiting for its model to download"
            }
        }
    }

    /// Global disable wins over a temporary pause because it remains in effect after the pause ends.
    /// A pending model download comes next: until it finishes nothing suggests in any app.
    private var status: Status {
        if !suggestionSettings.isGloballyEnabled { return .disabled }
        if suggestionSettings.isTemporarilyPaused { return .paused }
        if blockingDownload != nil { return .downloadingModel }
        return isOffInCurrentApplication ? .offInApp : .suggesting
    }

    private var blockingDownload: BlockingModelDownload? {
        BlockingModelDownload.current(
            engine: suggestionSettings.selectedEngine,
            runtimeState: runtimeModel.state,
            selectedModelFilename: runtimeModel.selectedModelFilename,
            downloads: modelDownloadManager.catalogDownloads
        )
    }

    /// Off by the same rules the menu's "Suggest in" switch shows: the app is on the disabled list,
    /// or it is a terminal, where Cotabby never suggests.
    private var isOffInCurrentApplication: Bool {
        guard let bundleIdentifier = externalApplication.application?.bundleIdentifier else { return false }
        return suggestionSettings.isApplicationDisabled(bundleIdentifier: bundleIdentifier)
            || TerminalAppDetector.isTerminal(bundleIdentifier: bundleIdentifier)
    }
}
