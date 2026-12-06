import Foundation

/// File overview:
/// Typing and Tab numbers for one stretch of use: all time, one day, or one app. The quality
/// counters (`SuggestionQualityMetricsStore`) keep one for each, and the Statistics page and the
/// menu line read keystrokes saved, its share of typing, and the Tab kept rate from them.
nonisolated struct UsageTally: Codable, Equatable, Sendable {
    /// Keys pressed in fields where suggestions are on, that typing the text takes: characters,
    /// Backspace and Delete, Return, and Tab presses that accepted text (input-method composition
    /// aside). Shortcuts and navigation do not count.
    var keystrokesPressed = 0
    /// Tab presses whose suggestion has been judged against the text the user kept, how many of
    /// those the user kept, and the characters they inserted that were kept.
    var tabPressesJudged = 0
    var tabPressesKept = 0
    var keptTabCharacters = 0

    /// Keystrokes the judged Tab presses saved: kept characters minus the presses.
    var keystrokesSaved: Int { keptTabCharacters - tabPressesJudged }

    /// The share of keystrokes Tab saved: saved over what typing everything would have taken (the
    /// keys pressed plus the ones saved). Nil before any key was counted.
    var savedShare: Double? {
        let withoutTab = keystrokesPressed + keystrokesSaved
        guard keystrokesPressed > 0, withoutTab > 0 else { return nil }
        return Double(keystrokesSaved) / Double(withoutTab)
    }

    /// The secondary rate: of the judged Tab presses, the share whose text (apart from trailing
    /// spaces) the user kept. A Tab that finishes a word counts the same as one that inserts a long
    /// word, so this says how often a Tab was right, not how much it saved.
    var tabKeptRate: Double? {
        guard tabPressesJudged > 0 else { return nil }
        return Double(tabPressesKept) / Double(tabPressesJudged)
    }

    mutating func add(_ savings: TabKeystrokeSavings) {
        tabPressesJudged += savings.tabPresses
        tabPressesKept += savings.keptTabPresses
        keptTabCharacters += savings.keptCharacters
    }

    static func + (lhs: UsageTally, rhs: UsageTally) -> UsageTally {
        UsageTally(
            keystrokesPressed: lhs.keystrokesPressed + rhs.keystrokesPressed,
            tabPressesJudged: lhs.tabPressesJudged + rhs.tabPressesJudged,
            tabPressesKept: lhs.tabPressesKept + rhs.tabPressesKept,
            keptTabCharacters: lhs.keptTabCharacters + rhs.keptTabCharacters
        )
    }
}

/// One app's tally, with the name to show for it (the latest seen).
nonisolated struct AppUsage: Codable, Equatable, Sendable {
    var name: String
    var tally = UsageTally()
}

/// The app a keystroke or a judged suggestion belongs to.
nonisolated struct UsageApp: Equatable, Sendable {
    let bundleIdentifier: String
    let name: String
}
