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
        let total = counters.total
        guard total.tabPressesJudged > 0, let share = total.savedShare else { return "No Tab presses judged yet" }
        var parts = ["\(total.keystrokesSaved.formatted()) keystrokes saved (\(Self.percent(share)))"]
        if let kept = total.tabKeptRate {
            parts.append("\(Self.percent(kept)) of Tabs kept")
        }
        return parts.joined(separator: " · ")
    }

    private static func percent(_ rate: Double) -> String {
        "\(Int((rate * 100).rounded()))%"
    }
}

/// The model download suggestions are waiting on: which model, its progress, and that nothing is
/// suggested until it finishes. Paused and failed transfers get the button that restarts them.
struct MenuBarModelDownloadCard: View {
    let download: BlockingModelDownload
    let onResume: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: isFailed ? "exclamationmark.triangle.fill" : "arrow.down.circle.fill")
                    .foregroundStyle(isFailed ? Color.orange : Color.blue)
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 0)
                if let actionTitle {
                    Button(actionTitle, action: onResume)
                        .font(.caption)
                        .buttonStyle(.borderless)
                }
            }
            // A failed transfer has no progress to show; the bar would only animate as if working.
            if !isFailed {
                ModelDownloadProgressBar(state: download.state)
            }
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var isFailed: Bool {
        if case .failed = download.state { return true }
        return false
    }

    private var title: String {
        switch download.state {
        case .failed: "\(download.model.displayName) download failed"
        case .paused: "\(download.model.displayName) download paused"
        default: "Downloading \(download.model.displayName)"
        }
    }

    private var actionTitle: String? {
        switch download.state {
        case .failed: "Retry"
        case .paused: "Resume"
        default: nil
        }
    }

    /// The transfer's numbers, then what they mean: Tako Tab suggests nothing until the model is there.
    private var detail: String {
        var parts: [String] = []
        switch download.state {
        case .downloading(let progress, let speed, let eta):
            parts = [progress.map(Self.percent), speed, eta.map { "ETA \($0)" }].compactMap { $0 }
        case .paused(let progress):
            parts = [progress.map(Self.percent)].compactMap { $0 }
        case .failed(let message):
            parts = [message]
        case .idle, .downloaded:
            break
        }
        parts.append("Suggestions start once the model has downloaded.")
        return parts.joined(separator: " · ")
    }

    private static func percent(_ fraction: Double) -> String {
        "\(Int((fraction * 100).rounded()))%"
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
