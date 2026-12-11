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
                    isOn: suggestionSettings.binding(\.completion.showsNextWordOnlyWhileTyping)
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

            Section("Chinese Input") {
                Picker(selection: suggestionSettings.binding(\.completion.pinyinSuggestions)) {
                    ForEach(PinyinSuggestionMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                } label: {
                    SettingsRowLabel(
                        title: "Suggestions While Typing Pinyin",
                        description: "While you type pinyin in a Chinese input method, suggest text that matches " +
                            "the keys you typed, in Chinese or English. Tab takes it in place of the input method's " +
                            "letters. Experimental; uses the local model.",
                        systemImage: "character.textbox"
                    )
                }
                .pickerStyle(.menu)
                .settingsItem(.pinyinSuggestions)
            }

            Section("When to Suggest") {
                Toggle(isOn: suggestionSettings.binding(\.completion.suggestWithinWords)) {
                    SettingsRowLabel(
                        title: "Suggest while typing a word",
                        description: "Show new suggestions before you finish a word. Turn off to wait for a space " +
                            "or punctuation. Suggestions already on screen still follow your typing.",
                        systemImage: "text.cursor"
                    )
                }
                .settingsItem(.suggestWithinWords)

                Toggle(isOn: suggestionSettings.binding(\.completion.isMultiLineEnabled)) {
                    SettingsRowLabel(
                        title: "Allow Multi-line Suggestions",
                        description: "Allow continuations that span more than one line. Off keeps suggestions to a single line.",
                        systemImage: "text.alignleft"
                    )
                }
                .settingsItem(.allowMultiLine)

                Toggle(isOn: suggestionSettings.binding(\.correction.suppressCompletionsOnTypo)) {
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
        suggestionSettings.binding(\.completion.suggestionTokenLimit)
    }
}
