import Charts
import SwiftUI

/// File overview:
/// "Statistics" detail pane: how much typing Tab saved and how often its text was kept, in more
/// detail than the menu line. All numbers come from the always-on usage counters
/// (`SuggestionQualityMetricsStore`): the totals, a daily trend of the last 30 days, a per-app
/// table with the apps typed in most first, a few insights drawn from them (`UsageInsights`, which
/// weighs each app by how much it is used), and the suggestion counts (shown, generated, withheld)
/// that used to sit in the Performance pane.
///
/// The main number is keystrokes saved: characters Tab inserted that the user kept, minus one per
/// Tab press, judged after the fact against the text they kept (`TabKeystrokeSavings`). The share
/// of Tab presses kept is shown second, with its definition, because it counts a Tab that finishes
/// a word the same as one that inserts a long word.
///
/// The page shows every model's use together by default; the model menu narrows every section to
/// one model's own counters (`Counters.byModel`), to compare models in real use.
struct StatisticsPaneView: View {
    @ObservedObject var qualityMetricsStore: SuggestionQualityMetricsStore
    /// "Today", injectable so offscreen renders and tests show a fixed month.
    var today: Date
    /// The model whose counters the page shows; nil for all models together.
    @State private var model: String?

    /// `model` preselects one model's counters (offscreen renders).
    init(qualityMetricsStore: SuggestionQualityMetricsStore, today: Date = Date(), model: String? = nil) {
        self.qualityMetricsStore = qualityMetricsStore
        self.today = today
        _model = State(initialValue: model)
    }

    private var counters: SuggestionQualityMetricsStore.Counters {
        model.flatMap { qualityMetricsStore.counters.byModel[$0] } ?? qualityMetricsStore.counters
    }

    var body: some View {
        SettingsPaneScaffold {
            summarySection
            insightsSection
            trendSection
            appsSection
            suggestionsSection
        }
    }

    // MARK: - Summary

    private var summarySection: some View {
        Section {
            HStack(alignment: .top, spacing: 24) {
                headline(
                    value: counters.total.tabPressesJudged > 0 ? counters.total.keystrokesSaved.formatted() : "–",
                    label: "keystrokes saved",
                    detail: counters.total.savedShare.map { "\(percent($0)) of your typing" } ?? "No Tab presses judged yet"
                )
                headline(
                    value: counters.total.tabKeptRate.map(percent) ?? "–",
                    label: "of Tab presses kept",
                    detail: "\(counters.total.tabPressesKept.formatted()) of \(counters.total.tabPressesJudged.formatted()) presses"
                )
                headline(
                    value: counters.total.keystrokesPressed.formatted(),
                    label: "keys typed",
                    detail: "in fields where Tako Tab is on"
                )
            }
            .padding(.vertical, 4)
            .settingsItem(.suggestionQualityStats)
            if model != nil {
                Text("Counted from the model's first use after Dec 8, 2026; earlier typing counts only under All Models.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text("Keystrokes saved are the characters Tab inserted that you kept, spaces and punctuation included, "
                + "minus one keystroke for each Tab press, out of what typing everything yourself would have taken. "
                + "Each suggestion is judged once you have written past it, so text deleted right after its Tab "
                + "saves nothing. Tab presses kept says how often a Tab was right, not how much it saved: finishing "
                + "a word counts the same as inserting a long one.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } header: {
            HStack {
                Text(sinceLabel)
                Spacer()
                modelPicker
                if model == nil, counters != SuggestionQualityMetricsStore.Counters() {
                    Button("Reset") { qualityMetricsStore.reset() }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                }
            }
        }
    }

    /// All models, then each model that has counters, the most typed with first.
    @ViewBuilder
    private var modelPicker: some View {
        let models = qualityMetricsStore.counters.byModel
            .sorted { $0.value.total.keystrokesPressed > $1.value.total.keystrokesPressed }
            .map(\.key)
        if !models.isEmpty {
            Picker("Model", selection: $model) {
                Text("All Models").tag(String?.none)
                ForEach(models, id: \.self) { name in
                    Text(RuntimeModelCatalog.displayName(for: name)).tag(String?.some(name))
                }
            }
            .labelsHidden()
            .fixedSize()
            .controlSize(.small)
        }
    }

    private func headline(value: String, label: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.system(size: 28, weight: .semibold, design: .rounded).monospacedDigit())
            Text(label)
                .font(.callout)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var sinceLabel: String {
        guard let since = counters.firstRecordedAt else { return "Typing Saved" }
        return "Typing Saved (since \(since.formatted(date: .abbreviated, time: .omitted)))"
    }

    // MARK: - Insights

    @ViewBuilder
    private var insightsSection: some View {
        let insights = UsageInsights.make(from: counters, today: today)
        if !insights.isEmpty {
            Section("Insights") {
                ForEach(insights, id: \.self) { insight in
                    Label(insight, systemImage: "lightbulb")
                        .font(.callout)
                }
            }
        }
    }

    // MARK: - Trend

    private struct DayPoint: Identifiable {
        let date: Date
        let saved: Int
        let share: Double?
        var id: Date { date }
    }

    private var lastThirtyDays: [DayPoint] {
        let calendar = Calendar.current
        return (0..<30).reversed().compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: calendar.startOfDay(for: today)) else { return nil }
            let tally = counters.byDay[SuggestionQualityMetricsStore.Counters.dayKey(date)] ?? UsageTally()
            return DayPoint(date: date, saved: max(tally.keystrokesSaved, 0), share: tally.savedShare)
        }
    }

    private var trendSection: some View {
        Section("Last 30 Days") {
            if lastThirtyDays.allSatisfy({ $0.saved == 0 }) {
                Text("Keystrokes saved per day will show here once you have used Tab for a while.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                trendChart
                Text(weekSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var trendChart: some View {
        Chart(lastThirtyDays) { point in
            BarMark(x: .value("Day", point.date, unit: .day), y: .value("Keystrokes saved", point.saved))
                .foregroundStyle(Color.green.gradient)
        }
        .chartYAxisLabel("keystrokes saved")
        .frame(height: 140)
    }

    private var weekSummary: String {
        let week = counters.tally(lastDays: 7, endingOn: today)
        let share = week.savedShare.map { ", \(percent($0)) of your typing" } ?? ""
        let kept = week.tabKeptRate.map { "; \(percent($0)) of Tab presses kept" } ?? ""
        return "Last 7 days: \(week.keystrokesSaved.formatted()) keystrokes saved\(share)\(kept)."
    }

    // MARK: - Apps

    private var appsSection: some View {
        Section("By App") {
            // The apps typed in most first: that is where the numbers mean the most.
            let apps = counters.byApp.values
                .filter { $0.tally.keystrokesPressed > 0 || $0.tally.tabPressesJudged > 0 }
                .sorted { $0.tally.keystrokesPressed > $1.tally.keystrokesPressed }
            if apps.isEmpty {
                Text("Each app's numbers will show here once you have typed in it.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                    GridRow {
                        Text("App")
                        Text("Keys typed").gridColumnAlignment(.trailing)
                        Text("Saved").gridColumnAlignment(.trailing)
                        Text("Of typing").gridColumnAlignment(.trailing)
                        Text("Tabs kept").gridColumnAlignment(.trailing)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    ForEach(apps.prefix(12), id: \.name) { app in
                        GridRow {
                            Text(app.name).lineLimit(1)
                            Text(app.tally.keystrokesPressed.formatted()).monospacedDigit()
                            Text(app.tally.keystrokesSaved.formatted()).monospacedDigit()
                            Text(app.tally.savedShare.map(percent) ?? "–").monospacedDigit()
                            Text(app.tally.tabKeptRate.map(percent) ?? "–").monospacedDigit()
                        }
                        .font(.callout)
                    }
                }
            }
        }
    }

    // MARK: - Suggestions

    private var suggestionsSection: some View {
        Section("Suggestions") {
            row("Shown", counters.shown.formatted())
            row("Generated", counters.generated.formatted())
            if counters.suppressedTotal > 0 {
                row("Withheld (\(counters.suppressedTotal.formatted()))", topSuppressionReasons)
            }
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
            Spacer()
            Text(value)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }

    private var topSuppressionReasons: String {
        counters.suppressedByReason
            .sorted { lhs, rhs in lhs.value == rhs.value ? lhs.key < rhs.key : lhs.value > rhs.value }
            .prefix(4)
            .map { "\($0.key) \($0.value)" }
            .joined(separator: ", ")
    }

    private func percent(_ rate: Double) -> String {
        UsageInsights.percent(rate)
    }
}
