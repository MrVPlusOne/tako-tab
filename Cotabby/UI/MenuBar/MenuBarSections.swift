import AppKit
import SwiftUI

/// File overview:
/// Small, focused components used by the menu-bar panel.
/// These stay purely presentational — all state derivation lives in `MenuBarView`.

/// A label with its switch at the row's trailing edge, so the menu's switches line up in one
/// column instead of each sitting right after its own label.
struct MenuBarSwitchRow: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }
}

/// The menu's line of usage numbers, read once each time the menu opens: keystrokes Tab saved, as a
/// count and as a share of what typing everything would have taken, then the share of Tab presses
/// whose text the user kept (`SuggestionQualityMetricsStore.Counters`).
struct MenuBarUsageStats: Equatable {
    let counters: SuggestionQualityMetricsStore.Counters

    var line: String {
        guard counters.tabPressesJudged > 0, let share = counters.savedShare else { return "No Tab presses judged yet" }
        var parts = ["\(counters.keystrokesSaved.formatted()) keystrokes saved (\(Self.percent(share)))"]
        if let kept = counters.tabKeptRate {
            parts.append("\(Self.percent(kept)) of Tabs kept")
        }
        return parts.joined(separator: " · ")
    }

    private static func percent(_ rate: Double) -> String {
        "\(Int((rate * 100).rounded()))%"
    }
}

/// A single permission row with a checkmark/x indicator and an inline "Grant" button.
///
/// The row measures the Grant button in screen coordinates so callers can anchor AppKit overlays
/// to the exact clicked control. That keeps the menu row presentational while still giving the
/// permission-guidance service the geometry it needs for its cross-window animation.
struct PermissionRow: View {
    let title: String
    let granted: Bool
    let action: (CGRect?) -> Void

    @State private var actionButtonFrame = CGRect.zero

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: granted ? "checkmark.circle.fill" : "xmark.circle")
                .font(.caption)
                .foregroundStyle(granted ? .green : .orange)

            Text(title)
                .font(.caption)

            Spacer(minLength: 0)

            if !granted {
                Button("Grant") {
                    action(actionButtonFrame.isEmpty ? nil : actionButtonFrame)
                }
                .font(.caption)
                .buttonStyle(.borderless)
                .foregroundStyle(.tint)
                .background(ScreenFrameReader(frameInScreen: $actionButtonFrame))
            }
        }
    }
}
