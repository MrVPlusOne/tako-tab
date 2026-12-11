import Foundation

/// File overview:
/// Every toneless pinyin reading of each Chinese character, read from the bundled
/// `pinyin_readings.txt` (built by `scripts/build_pinyin_readings.py` from mozillazg/pinyin-data).
///
/// Pinyin suggestions keep a suggestion consistent with the keys the writer has typed into a Chinese
/// input method (`PinyinKeyMatcher`). A polyphone has to match whichever syllable was typed (重 is
/// zhong and chong), so a one-reading transliteration such as `CFStringTransform` is not enough: the
/// table lists all of them. Readings are lowercase ASCII with ü written v, as on the keyboard.
///
/// Immutable after loading and shared by every matcher; `shared` loads it on first use (about 27,000
/// lines, a few milliseconds), which happens only once pinyin suggestions are switched on.
nonisolated final class PinyinReadings: Sendable {
    /// The table bundled with the app, or an empty table when the resource is missing.
    static let shared = PinyinReadings(bundle: .main)

    private let table: [Character: [String]]

    /// A table from `<character><TAB><reading>,<reading>...` lines.
    init(text: String) {
        var table: [Character: [String]] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1)
            guard parts.count == 2, let character = parts[0].first, parts[0].count == 1 else { continue }
            table[character] = parts[1].split(separator: ",").map(String.init)
        }
        self.table = table
    }

    convenience init(bundle: Bundle) {
        let text = bundle.url(forResource: "pinyin_readings", withExtension: "txt")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        self.init(text: text)
    }

    /// The character's readings, or none when it is not a Chinese character in the table.
    func readings(of character: Character) -> [String] {
        table[character] ?? []
    }

    var isEmpty: Bool { table.isEmpty }
}
