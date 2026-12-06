import LaunchAtLogin
import SwiftUI

/// File overview:
/// "General" detail pane: whether Tako Tab runs (on or off, at login, in the menu bar), the
/// welcome guide and resetting every setting. What suggestions do lives in Suggestions, how they
/// look in Appearance and what the model reads in Context, which keeps this pane short. Each row
/// carries a leading SF Symbol via `SettingsRowLabel` so the list reads at a glance.
struct GeneralPaneView: View {
    @ObservedObject var suggestionSettings: SuggestionSettingsModel
    let onShowWelcome: () -> Void

    /// Gates the destructive reset behind an explicit confirmation so a stray click can't wipe a
    /// user's entire configuration.
    @State private var isShowingResetConfirmation = false

    var body: some View {
        SettingsPaneScaffold {
            Section("Status") {
                Toggle(isOn: suggestionSettings.binding(\.isGloballyEnabled) { $0.setGloballyEnabled($1) }) {
                    SettingsRowLabel(
                        title: "Enable Globally",
                        description: "Turn Tako Tab off everywhere without quitting the app.",
                        systemImage: "power"
                    )
                }
                .settingsItem(.enableGlobally)

                // Backed by `SMAppService.mainApp` via the LaunchAtLogin package, which owns the
                // observable for the login-item status and refreshes the toggle if the user changes
                // it in System Settings while Cotabby is open.
                LaunchAtLogin.Toggle {
                    SettingsRowLabel(
                        title: "Open at Login",
                        description: "Start Tako Tab automatically when you log in to your Mac.",
                        systemImage: "arrow.right.circle"
                    )
                }
                .settingsItem(.openAtLogin)

                Toggle(isOn: suggestionSettings.binding(\.isMenuBarIconVisible) { $0.setMenuBarIconVisible($1) }) {
                    SettingsRowLabel(
                        title: "Show Tako Tab in Menu Bar",
                        description: "Keep Tako Tab's icon in the menu bar. If hidden, open Tako Tab again to show Settings.",
                        systemImage: "menubar.rectangle"
                    )
                }
                .settingsItem(.showMenuBarIcon)
            }

            Section("Help") {
                LabeledContent {
                    Button("Open Welcome Guide") {
                        onShowWelcome()
                    }
                } label: {
                    SettingsRowLabel(
                        title: "Onboarding",
                        description: "Replay the first-run setup walkthrough.",
                        systemImage: "graduationcap"
                    )
                }
                .settingsItem(.onboarding)
            }

            Section("Reset") {
                LabeledContent {
                    Button("Reset All Settings…", role: .destructive) {
                        isShowingResetConfirmation = true
                    }
                } label: {
                    SettingsRowLabel(
                        title: "Reset All Settings",
                        description: "Restore every Tako Tab setting to its original default. This does not change " +
                            "macOS permissions, your Open at Login choice, or your statistics.",
                        systemImage: "arrow.counterclockwise"
                    )
                }
                .settingsItem(.resetAllSettings)
            }
        }
        .confirmationDialog(
            "Reset all settings to their defaults?",
            isPresented: $isShowingResetConfirmation,
            titleVisibility: .visible
        ) {
            Button("Reset All Settings", role: .destructive) {
                suggestionSettings.resetToDefaults()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every Tako Tab setting returns to its original default. This can't be undone.")
        }
    }
}
