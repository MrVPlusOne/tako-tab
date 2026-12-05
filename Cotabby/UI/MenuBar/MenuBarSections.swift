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

/// The menu's line of usage numbers, read once each time the menu opens: words taken with Tab, and
/// how many of the words taken with Tab the user kept rather than deleting or rewriting right after
/// (the completion log's judgment, so only while debug recording is on), all time and over the
/// most recent suggestions.
struct MenuBarUsageStats: Equatable {
    let acceptedWords: Int
    let counters: SuggestionQualityMetricsStore.Counters

    var line: String {
        guard acceptedWords > 0 else { return "No words accepted yet" }
        var parts = ["\(acceptedWords.formatted()) words accepted"]
        if let kept = counters.keptRate {
            parts.append("\(Self.percent(kept)) kept")
        }
        if let recent = counters.recentKeptRate {
            parts.append("last \(counters.recentJudgments.count): \(Self.percent(recent))")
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
