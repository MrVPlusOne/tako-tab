import Foundation

/// A bundled SymSpell frequency dictionary, the word list that finishes a word the model left
/// unfinished. The raw value is the ISO 639-1 language code.
nonisolated enum SpellingDictionaryLanguage: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case english = "en"
    case german = "de"
    case spanish = "es"
    case french = "fr"
    case hebrew = "he"
    case italian = "it"
    case russian = "ru"
    case turkish = "tr"
    case macedonian = "mk"

    var id: String { rawValue }

    /// English name, as the user's languages are stored (`LanguageCatalog`).
    var displayName: String {
        switch self {
        case .english: return "English"
        case .german: return "German"
        case .spanish: return "Spanish"
        case .french: return "French"
        case .hebrew: return "Hebrew"
        case .italian: return "Italian"
        case .russian: return "Russian"
        case .turkish: return "Turkish"
        case .macedonian: return "Macedonian"
        }
    }

    /// Resource basename from the upstream SymSpell frequency-dictionary folder.
    var resourceName: String {
        switch self {
        case .english: return "frequency_dictionary_en_82_765"
        case .german: return "de-100k"
        // Upstream ships the Spanish list as "es-100l" (letter "l", not the "k" every other language
        // uses); the bundled file is named es-100l.txt to match, so this divergence is intentional.
        case .spanish: return "es-100l"
        case .french: return "fr-100k"
        case .hebrew: return "he-100k"
        case .italian: return "it-100k"
        case .russian: return "ru-100k"
        // Not from SymSpell (it publishes no Turkish or Macedonian list): built from OpenSubtitles
        // frequencies filtered through Hunspell, as documented in SpellingDictionaries/NOTICE.md.
        case .turkish: return "tr-100k"
        case .macedonian: return "mk-100k"
        }
    }

    /// Locale for case conversion. Turkish pairs dotted and dotless i differently from every
    /// other bundled language (I ↔ ı, İ ↔ i), so locale-free `lowercased()` would turn a
    /// capitalized Turkish word into one the dictionary does not contain.
    var caseLocale: Locale {
        Locale(identifier: rawValue)
    }
}

/// Which bundled word lists apply to the user: the ones for the languages they write in (Settings >
/// Suggestions > Languages), matched by English name. A language with no bundled list (Chinese, say)
/// adds none, so a user who writes only in such languages has no list and words are left to the model.
nonisolated enum SpellingDictionaryCatalog {
    static func languages(forResponseLanguages names: [String]) -> [SpellingDictionaryLanguage] {
        let requested = Set(names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        return SpellingDictionaryLanguage.allCases.filter { requested.contains($0.displayName.lowercased()) }
    }
}
