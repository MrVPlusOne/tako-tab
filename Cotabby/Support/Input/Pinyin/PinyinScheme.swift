import Foundation

/// File overview:
/// How the writer types a syllable: as itself (full pinyin) or as two keys (Sogou Shuangpin).
///
/// Pinyin suggestions match the keys an input method has collected against characters' readings,
/// so the reading has to be turned into the keys of the writer's scheme. The scheme is a setting
/// (`SuggestionSettingsData`), not detected: input methods do not report it.
///
/// Sogou Shuangpin, from Sogou's published key chart: zh, ch and sh are on V, I and U, every other
/// initial on its own key; each final has one key (`ing` on `;`); a syllable without an initial is O
/// followed by its final's key (an → `oj`, ai → `ol`). So 窗 chuang is `id`, 中文 is `vs wf`.
nonisolated enum PinyinScheme: String, Codable, CaseIterable, Sendable {
    case fullPinyin
    case sogouShuangpin

    /// The keys for one toneless syllable (ü written v), or nil when the scheme has no keys for it
    /// (interjections such as m, n, ng, hm have no Shuangpin spelling).
    func keys(forSyllable syllable: String) -> String? {
        switch self {
        case .fullPinyin:
            return syllable
        case .sogouShuangpin:
            let initial = Self.initials.first { syllable.hasPrefix($0) && syllable.count > $0.count } ?? ""
            let final = String(syllable.dropFirst(initial.count))
            guard let finalKey = Self.sogouFinalKeys[final] else { return nil }
            if initial.isEmpty { return "o" + finalKey }
            return (Self.sogouInitialKeys[initial] ?? initial) + finalKey
        }
    }

    /// Whether `key` can be part of a composition in this scheme: the letters, and in Sogou
    /// Shuangpin also `;` (the final ing).
    func composes(_ key: Character) -> Bool {
        if key.isASCII, key.isLowercase, key.isLetter { return true }
        return (self == .sogouShuangpin && key == ";") || (self == .fullPinyin && key == "'")
    }

    private static let initials = [
        "zh", "ch", "sh", "b", "p", "m", "f", "d", "t", "n", "l", "g", "k", "h", "j", "q", "x", "r", "z", "c", "s",
        "y", "w"
    ]
    private static let sogouInitialKeys = ["zh": "v", "ch": "i", "sh": "u"]
    private static let sogouFinalKeys: [String: String] = [
        "iu": "q", "ia": "w", "ua": "w", "e": "e", "er": "r", "uan": "r", "van": "r", "ue": "t", "ve": "t",
        "uai": "y", "v": "y", "u": "u", "i": "i", "o": "o", "uo": "o", "un": "p", "vn": "p", "a": "a",
        "iong": "s", "ong": "s", "iang": "d", "uang": "d", "en": "f", "eng": "g", "ang": "h", "an": "j",
        "ao": "k", "ai": "l", "ing": ";", "ei": "z", "ie": "x", "iao": "c", "ui": "v", "ou": "b",
        "in": "n", "ian": "m"
    ]
}

/// The setting for pinyin suggestions: off, or on with the scheme the user types syllables in.
/// Stored by raw value (`cotabbyPinyinSuggestions`).
nonisolated enum PinyinSuggestionMode: String, Codable, CaseIterable, Sendable {
    case off
    case fullPinyin
    case sogouShuangpin

    /// The scheme keys are matched in, or nil when the feature is off.
    var scheme: PinyinScheme? {
        switch self {
        case .off: nil
        case .fullPinyin: .fullPinyin
        case .sogouShuangpin: .sogouShuangpin
        }
    }

    var title: String {
        switch self {
        case .off: "Off"
        case .fullPinyin: "Full pinyin"
        case .sogouShuangpin: "Sogou Shuangpin"
        }
    }
}
