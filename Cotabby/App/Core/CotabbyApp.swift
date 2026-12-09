import SwiftUI

/// File overview:
/// Declares the SwiftUI app entry point and hosts the optional menu-bar scene that renders
/// Cotabby's compact status UI. Shared services are injected through `AppDelegate`.
///
/// `@main` marks the single process entry point for a Swift app.
@main
struct CotabbyApp: App {
    /// Bridges old-style AppKit lifecycle callbacks into a SwiftUI app.
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    /// Scene declarations cannot directly observe the delegate's nested settings object. This
    /// projection watches the same durable key so SwiftUI re-evaluates status-item insertion as
    /// soon as Settings changes it; the settings model remains the app-facing preference API.
    @AppStorage(SuggestionSettingsStore.menuBarIconVisibleDefaultsKey)
    private var isMenuBarIconVisible = true

    /// Defines the menu bar extra that surfaces Cotabby's activation, engine, and permission state.
    var body: some Scene {
        MenuBarExtra(isInserted: menuBarIconVisibilityBinding) {
            MenuBarView(
                permissionManager: appDelegate.permissionManager,
                runtimeModel: appDelegate.runtimeModel,
                modelDownloadManager: appDelegate.modelDownloadManager,
                permissionGuidanceController: appDelegate.permissionGuidanceController,
                suggestionSettings: appDelegate.suggestionSettings,
                latestExternalApplication: { appDelegate.focusModel.externalApplication.application },
                usageStats: {
                    MenuBarUsageStats(counters: appDelegate.qualityMetricsStore.counters)
                },
                onOpenSettings: {
                    appDelegate.settingsCoordinator.showSettings()
                },
                onOpenCompletionLog: {
                    appDelegate.completionLogWindowCoordinator.show()
                }
            )
        } label: {
            MenuBarStatusLabelView(
                suggestionSettings: appDelegate.suggestionSettings,
                externalApplication: appDelegate.focusModel.externalApplication,
                runtimeModel: appDelegate.runtimeModel,
                modelDownloadManager: appDelegate.modelDownloadManager
            )
        }
        .menuBarExtraStyle(.window)
        // The app menu is only on screen while Settings makes Cotabby `.regular`
        // (`SettingsActivationPolicy`), and there users expect the standard "Settings…" ⌘, item.
        // SwiftUI only generates that item for a `Settings` scene, which Cotabby deliberately does not
        // use: `SettingsCoordinator` owns the one AppKit window and the activation-policy switch, so a
        // second, SwiftUI-owned settings window would bypass both. Filling the `.appSettings` slot
        // routes the standard item to that same coordinator.
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    appDelegate.settingsCoordinator.showSettings()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            // Cotabby ships no Help Book, so the default "Cotabby Help" item only opens a
            // "Help isn't available" alert; the wiki is linked from Settings > About instead.
            CommandGroup(replacing: .help) {}
        }
    }

    /// SwiftUI owns insertion/removal of the status item, while the settings model remains the
    /// single durable source of truth. The setter writes only through the model; `@AppStorage`
    /// observes the same `UserDefaults` key, so the getter and the scene re-evaluate off that one
    /// write instead of persisting the value twice (which could drift if model-side validation is
    /// ever added). A test host (unit tests, model evals) never shows the icon: it runs no services,
    /// and its icon on the user's menu bar only looked like a second copy of the app.
    private var menuBarIconVisibilityBinding: Binding<Bool> {
        Binding(
            get: { isMenuBarIconVisible && !CotabbyAppEnvironment.isRunningUnderXCTest },
            set: { appDelegate.suggestionSettings.set(\.presentation.isMenuBarIconVisible, $0) }
        )
    }
}
