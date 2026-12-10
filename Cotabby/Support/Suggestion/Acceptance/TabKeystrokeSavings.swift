import Foundation

/// File overview:
/// What one suggestion's Tab presses saved, judged after the fact against the text the user kept
/// after it (the completion log's judgment, `CompletionContinuation`).
///
/// Keystrokes are the measure because a Tab's worth depends on how much typing it replaces: a Tab
/// that finishes "pl" with "easant" saves 6 keystrokes, one that adds the last "s" of a word saves
/// one, and one whose word is deleted right after saves nothing. Every inserted character the user
/// kept counts, spaces and punctuation too; the Tab presses themselves are not counted against it
/// (Dec 10, 2026), since pressing Tab again is not like finding and pressing the right letter.
/// `SuggestionQualityMetricsStore` adds these up for the menu and Settings > Performance.
nonisolated struct TabKeystrokeSavings: Equatable, Sendable {
    /// Tab presses that inserted part of the suggestion.
    let tabPresses: Int
    /// Tab presses whose text, apart from trailing spaces, the user kept.
    let keptTabPresses: Int
    /// Characters inserted by Tab that are still in the kept text.
    let keptCharacters: Int

    /// Keystrokes the Tab presses saved: the inserted characters the user kept.
    var keystrokesSaved: Int { keptCharacters }

    init(tabPresses: Int, keptTabPresses: Int, keptCharacters: Int) {
        self.tabPresses = tabPresses
        self.keptTabPresses = keptTabPresses
        self.keptCharacters = keptCharacters
    }

    /// `displayed` is the suggestion as far as it reached on screen and `tabbed` the stretches of
    /// it each Tab press inserted, both in characters from the suggestion's caret; `kept` is the
    /// field's text after that caret once the user had moved on. The kept part of the suggestion
    /// is its longest common prefix with `kept`, so a word whose ending was deleted keeps the
    /// letters still there. Leading spaces are compared apart: the field may already have held the
    /// space a suggestion starts with, and then the Tab did not insert it.
    init(displayed: String, tabbed: [Range<Int>], kept: String) {
        let displayedCharacters = Array(displayed)
        let lead = displayedCharacters.prefix { $0.isWhitespace }.count
        let keptCharacters = Array(kept)
        let keptLead = keptCharacters.prefix { $0.isWhitespace }.count
        var common = 0
        while lead + common < displayedCharacters.count, keptLead + common < keptCharacters.count,
              displayedCharacters[lead + common] == keptCharacters[keptLead + common] {
            common += 1
        }
        // The end of the kept part, and where it starts: at the caret when the kept text has the
        // suggestion's leading spaces too, else after them.
        let keptEnd = lead + common
        let keptStart = Array(keptCharacters.prefix(keptLead)) == Array(displayedCharacters.prefix(lead)) ? 0 : lead

        var characters = 0
        var keptPresses = 0
        for span in tabbed {
            let upper = min(span.upperBound, displayedCharacters.count)
            characters += max(0, min(upper, keptEnd) - max(span.lowerBound, keptStart))
            let lastVisible = (span.lowerBound..<upper).last { !displayedCharacters[$0].isWhitespace }
            if keptEnd >= (lastVisible.map { $0 + 1 } ?? upper) { keptPresses += 1 }
        }
        self.init(tabPresses: tabbed.count, keptTabPresses: keptPresses, keptCharacters: characters)
    }
}
