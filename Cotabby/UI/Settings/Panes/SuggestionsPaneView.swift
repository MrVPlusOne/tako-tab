import SwiftUI

/// File overview:
/// "Suggestions" detail pane (called Writing until Dec 5, 2026): what a suggestion holds and when
/// one appears. How long it is, whether it may start inside a word, run onto another line or show
/// after a misspelled word, and which languages it is written in (which also picks the word lists
/// that finish an unfinished word, `SpellingDictionaryCatalog`). How it looks is the Appearance pane's; what the model reads
/// is the Context pane's; the keys that take it are in Shortcuts.
struct SuggestionsPaneView: View {
    @ObservedObject var suggestionSettings: SuggestionSettingsModel

    var body: some View {
        SettingsPaneScaffold {
            Section("Length") {
                LabeledContent {
                    HStack(spacing: 8) {
                        TextField("", value: tokenLimitBinding, format: .number)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 56)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Suggestion length in tokens")
                        Stepper("", value: tokenLimitBinding, in: SuggestionLength.tokenLimits)
                            .labelsHidden()
                            .accessibilityLabel("Suggestion length in tokens")
                    }
                } label: {
                    SettingsRowLabel(
                        title: "Length (tokens)",
                        description: "Show the whole words that fit in this many tokens, always at least one. " +
                            "About four tokens make three English words. Accepting a word shows the next one.",
                        systemImage: "ruler"
                    )
                }
                .settingsItem(.length)

                Toggle(
                    isOn: suggestionSettings.binding(\.showsNextWordOnlyWhileTyping) {
                        $0.setShowsNextWordOnlyWhileTyping($1)
                    }
                ) {
                    SettingsRowLabel(
                        title: "Only Show the Next Word While Typing Fast",
                        description: "While you type quickly, show just the next word. The rest of the " +
                            "suggestion appears when you pause or accept a word with Tab.",
                        systemImage: "hare"
                    )
                }
                .settingsItem(.nextWordOnlyWhileTyping)
            }

            Section("When to Suggest") {
                Toggle(isOn: suggestionSettings.binding(\.suggestWithinWords) { $0.setSuggestWithinWords($1) }) {
                    SettingsRowLabel(
                        title: "Suggest while typing a word",
                        description: "Show new suggestions before you finish a word. Turn off to wait for a space " +
                            "or punctuation. Suggestions already on screen still follow your typing.",
                        systemImage: "text.cursor"
                    )
                }
                .settingsItem(.suggestWithinWords)

                Toggle(isOn: suggestionSettings.binding(\.isMultiLineEnabled) { $0.setMultiLineEnabled($1) }) {
                    SettingsRowLabel(
                        title: "Allow Multi-line Suggestions",
                        description: "Allow continuations that span more than one line. Off keeps suggestions to a single line.",
                        systemImage: "text.alignleft"
                    )
                }
                .settingsItem(.allowMultiLine)

                Toggle(isOn: suggestionSettings.binding(\.suppressCompletionsOnTypo) { $0.setSuppressCompletionsOnTypo($1) }) {
                    SettingsRowLabel(
                        title: "Hide Suggestions on Typo",
                        description: "Pause suggestions while a finished word looks misspelled.",
                        systemImage: "eye.slash"
                    )
                }
                .settingsItem(.hideSuggestionsOnTypo)
            }

            // The editor suppresses its own title so the Section header carries the heading.
            Section("Languages") {
                LanguageTagsEditor(suggestionSettings: suggestionSettings, showsTitleHeader: false)
                    .padding(.vertical, 6)
                    .settingsItem(.languages)
            }
        }
    }

    /// The field commits a parsed integer on Return or focus loss, and the setter clamps it, so a
    /// typed and a stepped value land in the same range.
    private var tokenLimitBinding: Binding<Int> {
        suggestionSettings.binding(\.suggestionTokenLimit) { $0.setSuggestionTokenLimit($1) }
    }
}
