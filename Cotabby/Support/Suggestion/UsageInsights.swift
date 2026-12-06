import Foundation

/// File overview:
/// A few plain sentences about the usage counters for the Statistics page: where most typing
/// happens, where Tab saves the most of it, where its text is kept least, and how this week
/// compares with the last. Each insight needs enough data behind it (`minimumKeystrokes`,
/// `minimumTabs`) so a handful of keystrokes never turns into a confident-sounding claim.
///
/// Comparing apps by their raw rates favors the ones used least: 3 kept Tabs out of 3 reads as
/// 100%. So apps are ranked by a usage-weighted rate (`weightedRate`) that starts from the overall
/// rate and moves to the app's own only as its usage grows, and an app is singled out only when
/// that weighted rate stands apart. The sentences still quote the app's own rate.
enum UsageInsights {
    static let minimumKeystrokes = 300
    static let minimumTabs = 20
    /// How much usage weighs as much as the overall rate when ranking apps: an app with this many
    /// keys typed (or Tabs judged) sits halfway between the overall rate and its own.
    static let keystrokeWeight = 1_000.0
    static let tabWeight = 50.0

    static func make(
        from counters: SuggestionQualityMetricsStore.Counters, today: Date, calendar: Calendar = .current
    ) -> [String] {
        var insights: [String] = []
        let total = counters.total
        let apps = counters.byApp.values.filter { $0.tally.keystrokesPressed >= minimumKeystrokes }

        if apps.count >= 2, let busiest = apps.max(by: { $0.tally.keystrokesPressed < $1.tally.keystrokesPressed }),
           total.keystrokesPressed > 0 {
            let share = Double(busiest.tally.keystrokesPressed) / Double(total.keystrokesPressed)
            insights.append("You type the most in \(busiest.name): \(percent(share)) of your keys.")
        }

        if apps.count >= 2, let overall = total.savedShare,
           let best = apps.max(by: { weightedSavedShare($0.tally, overall: overall) < weightedSavedShare($1.tally, overall: overall) }),
           let share = best.tally.savedShare, share > 0, weightedSavedShare(best.tally, overall: overall) > overall {
            insights.append("Tab saves the most typing in \(best.name): \(percent(share)) of it.")
        }

        if let overall = total.tabKeptRate,
           let weakest = counters.byApp.values
               .filter({ $0.tally.tabPressesJudged >= minimumTabs })
               .min(by: { weightedKeptRate($0.tally, overall: overall) < weightedKeptRate($1.tally, overall: overall) }),
           let rate = weakest.tally.tabKeptRate, weightedKeptRate(weakest.tally, overall: overall) < overall - 0.1 {
            insights.append("In \(weakest.name) you keep \(percent(rate)) of Tab presses, against \(percent(overall)) "
                + "overall: suggestions there go wrong more often.")
        }

        let thisWeek = counters.tally(lastDays: 7, endingOn: today, calendar: calendar)
        let lastWeekEnd = calendar.date(byAdding: .day, value: -7, to: today) ?? today
        let lastWeek = counters.tally(lastDays: 7, endingOn: lastWeekEnd, calendar: calendar)
        if thisWeek.keystrokesPressed >= minimumKeystrokes, lastWeek.keystrokesPressed >= minimumKeystrokes,
           let now = thisWeek.savedShare, let before = lastWeek.savedShare {
            let change = Int(((now - before) * 100).rounded())
            let trend = change > 0 ? "up from" : change < 0 ? "down from" : "the same as"
            insights.append("In the last 7 days Tab saved \(percent(now)) of your typing, \(trend) \(percent(before)) "
                + "the week before.")
        }
        return insights
    }

    /// `hits` out of `trials`, pulled toward `overall` as if `weight` more trials had gone at the
    /// overall rate: little usage stays near `overall`, a lot reaches the app's own rate.
    static func weightedRate(hits: Double, trials: Double, overall: Double, weight: Double) -> Double {
        (hits + weight * overall) / (trials + weight)
    }

    static func percent(_ rate: Double) -> String {
        "\(Int((rate * 100).rounded()))%"
    }

    private static func weightedSavedShare(_ tally: UsageTally, overall: Double) -> Double {
        weightedRate(hits: Double(tally.keystrokesSaved), trials: Double(tally.keystrokesPressed + tally.keystrokesSaved),
                     overall: overall, weight: keystrokeWeight)
    }

    private static func weightedKeptRate(_ tally: UsageTally, overall: Double) -> Double {
        weightedRate(hits: Double(tally.tabPressesKept), trials: Double(tally.tabPressesJudged),
                     overall: overall, weight: tabWeight)
    }
}
