import Foundation

/// File overview:
/// The toneless pinyin readings used to type each Chinese character, read from the bundled
/// `pinyin_readings.txt` (built by `scripts/build_pinyin_readings.py` from mozillazg/pinyin-data).
///
/// Pinyin suggestions keep a suggestion consistent with the keys the writer has typed into a Chinese
/// input method (`PinyinKeyMatcher`). A polyphone has to match whichever syllable was typed (重 is
/// zhong and chong), so a one-reading transliteration such as `CFStringTransform` is not enough: the
/// table keeps its modern dictionary readings, falling back to the full source for uncovered characters. Readings are lowercase ASCII with ü written v, as on the keyboard.
///
/// Immutable after loading and shared by every matcher; `shared` loads it on first use (about 27,000
/// lines, a few milliseconds), which happens only once pinyin suggestions are switched on.
nonisolated final class PinyinReadings: Sendable {
    /// The table bundled with the app, or an empty table when the resource is missing.
    static let shared = PinyinReadings(bundle: .main)

    private let table: [Character: [String]]
    private let full: [String: Set<Character>]
    private let shuangpin: [String: Set<Character>]

    /// A table from `<character><TAB><reading>,<reading>...` lines.
    init(text: String) {
        var table: [Character: [String]] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1)
            guard parts.count == 2, let character = parts[0].first, parts[0].count == 1 else { continue }
            table[character] = parts[1].split(separator: ",").map(String.init)
        }
        self.table = table
        var full: [String: Set<Character>] = [:]
        for (character, readings) in table {
            for reading in readings { full[reading, default: []].insert(character) }
        }
        self.full = full
        var shuangpin: [String: Set<Character>] = [:]
        for (reading, characters) in full {
            if let code = PinyinScheme.sogouShuangpin.keys(forSyllable: reading) {
                shuangpin[code, default: []].formUnion(characters)
            }
        }
        self.shuangpin = shuangpin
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

    /// Next characters for either a complete syllable or the partial last syllable. The
    /// reverse maps are built once with the reading table and preserve every polyphone.
    func characters(for remaining: String, scheme: PinyinScheme) -> Set<Character> {
        guard !remaining.isEmpty else { return [] }
        let codes = scheme == .fullPinyin ? full : shuangpin
        if scheme == .sogouShuangpin, remaining.count >= 2 { return codes[String(remaining.prefix(2))] ?? [] }
        var result = Set<Character>()
        for (code, characters) in codes where remaining.hasPrefix(code) || code.hasPrefix(remaining) {
            result.formUnion(characters)
        }
        return result
    }

    var isEmpty: Bool { table.isEmpty }
}
