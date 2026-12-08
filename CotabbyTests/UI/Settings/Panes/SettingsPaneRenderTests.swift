import CryptoKit
import SwiftUI
import XCTest
@testable import Cotabby

/// A key store that keeps nothing on disk: the render never loads or saves typing history.
private struct RenderKeyStore: TypingHistoryKeyStore {
    func existingKey() throws -> SymmetricKey? { nil }
    func createKey() throws -> SymmetricKey { SymmetricKey(size: .bits256) }
    func deleteKey() throws {}
}

/// Pictures of the Settings window's sidebar and panes, to review their layout without opening the
/// app or touching the user's settings. Opt-in: `TEST_RUNNER_COTABBY_RENDER_OUT=<folder>` writes
/// `settings-<pane>.png` (light) there, each pane beside the sidebar with that pane selected. The
/// Statistics pane shows a month of made-up usage so its chart, table and insights are filled in.
/// Run with `-only-testing:CotabbyTests/SettingsPaneRenderTests`.
@MainActor
final class SettingsPaneRenderTests: XCTestCase {
    func test_renderEveryPaneBesideTheSidebar() async throws {
        guard let out = ProcessInfo.processInfo.environment["COTABBY_RENDER_OUT"] else {
            throw XCTSkip("Set TEST_RUNNER_COTABBY_RENDER_OUT")
        }
        let defaults = IsolatedUserDefaults.make()
        let settings = SuggestionSettingsModel(configuration: .standard, userDefaults: defaults)
        let permissions = PermissionManager()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = TypingHistoryStore(
            vault: TypingHistoryVault(fileURL: directory.appendingPathComponent("history"), keyStore: RenderKeyStore()),
            userDefaults: defaults, loadsArchive: false
        )
        let statistics = Self.sampleStatistics(defaults: defaults)

        let panes: [(SettingsCategory, AnyView)] = [
            (.general, AnyView(GeneralPaneView(suggestionSettings: settings, onShowWelcome: {}))),
            (.suggestions, AnyView(SuggestionsPaneView(suggestionSettings: settings))),
            (.appearance, AnyView(AppearancePaneView(suggestionSettings: settings))),
            (.context, AnyView(ContextPaneView(suggestionSettings: settings, permissionManager: permissions, typingHistory: history))),
            (.shortcuts, AnyView(ShortcutsPaneView(suggestionSettings: settings))),
            (.apps, AnyView(AppsPaneView(suggestionSettings: settings))),
            (.about, AnyView(AboutPaneView())),
            (.statistics, AnyView(StatisticsPaneView(qualityMetricsStore: statistics))),
            (.statistics, AnyView(StatisticsPaneView(qualityMetricsStore: statistics, model: Self.sampleModels[1]))),
            (.debug, AnyView(PerformancePaneView(
                suggestionSettings: settings, performanceMetricsStore: PerformanceMetricsStore(userDefaults: defaults),
                systemMetricsStore: SystemMetricsStore()
            )))
        ]
        var rendered: Set<SettingsCategory> = []
        for (category, pane) in panes {
            let navigation = SettingsNavigationModel()
            navigation.selection = category
            let window = HStack(spacing: 0) {
                SettingsSidebarView(navigation: navigation, attentionCategories: [], onQuit: {})
                    .frame(width: 300)
                Divider()
                pane.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            let png = try await OffscreenViewRenderer.png(window, size: CGSize(width: 1020, height: 900))
            let name = rendered.insert(category).inserted ? category.rawValue : "\(category.rawValue)-one-model"
            try png.write(to: URL(fileURLWithPath: out).appendingPathComponent("settings-\(name).png"))
        }
    }

    private static let sampleModels = ["Qwen3.5-2B-Base.i1-Q6_K.gguf", "Qwen2.5-Coder-3B.i1-Q6_K.gguf"]

    /// A month of usage across three apps, enough for every insight to speak, on one model for the
    /// first two weeks and another after.
    private static func sampleStatistics(defaults: UserDefaults) -> SuggestionQualityMetricsStore {
        var model = sampleModels[0]
        let store = SuggestionQualityMetricsStore(userDefaults: defaults, currentModel: { model })
        let apps = [
            UsageApp(bundleIdentifier: "com.google.Chrome.app.takode", name: "Takode"),
            UsageApp(bundleIdentifier: "com.tinyspeck.slackmacgap", name: "Slack"),
            UsageApp(bundleIdentifier: "com.apple.mail", name: "Mail")
        ]
        let calendar = Calendar.current
        for day in 0..<30 {
            guard let date = calendar.date(byAdding: .day, value: -day, to: Date()) else { continue }
            model = sampleModels[day < 14 ? 1 : 0]
            for (index, app) in apps.enumerated() {
                let keys = 200 + (day * 37 + index * 91) % 400
                for _ in 0..<keys { store.recordKeystroke(in: app, at: date) }
                let tabs = 8 + (day + index * 3) % 12
                let kept = index == 1 ? tabs / 2 : tabs - (day % 3)
                let perTab = day < 7 ? 7 : 5
                store.recordJudgedTabs(
                    TabKeystrokeSavings(tabPresses: tabs, keptTabPresses: kept, keptCharacters: kept * perTab), in: app, model: model, at: date
                )
            }
        }
        for _ in 0..<1_800 { store.recordShown() }
        for _ in 0..<2_400 { store.recordGenerated() }
        for _ in 0..<130 { store.recordSuppressed(reason: "lowConfidence") }
        return store
    }
}
