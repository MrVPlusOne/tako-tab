import Foundation

/// File overview:
/// Whether Chinese text is consistent with the keys the writer has typed into an input method.
///
/// A character matches at a key offset when one of its readings' keys (`PinyinScheme`) equals the
/// keys there (a whole syllable), or, for the last character, when the remaining keys are the start
/// of a reading's keys (the syllable still being typed: `vsw` is 中 plus the start of 文). Several
/// offsets can be reachable at once (`xian` is 先, or 西 then 安), so the matcher keeps a set of them.
/// Once an offset reaches the end of the keys, every key is explained and what follows is free.
///
/// Pure value; `PinyinReadingConstraint` holds one per search path.
nonisolated struct PinyinKeyMatcher: Sendable {
    let keys: [Character]
    let scheme: PinyinScheme
    let readings: PinyinReadings

    init(keys: String, scheme: PinyinScheme, readings: PinyinReadings = .shared) {
        self.keys = Array(keys)
        self.scheme = scheme
        self.readings = readings
    }

    /// The offsets reachable after `character` from `offsets`, or nil when it explains no keys there
    /// (it is not Chinese, or none of its readings fits). An offset equal to `keys.count` means every
    /// key is explained.
    func advance(_ offsets: Set<Int>, over character: Character) -> Set<Int>? {
        let codes = readings.readings(of: character).compactMap { scheme.keys(forSyllable: $0) }.map(Array.init)
        guard !codes.isEmpty else { return nil }
        var reached = Set<Int>()
        for offset in offsets where offset < keys.count {
            let rest = keys[offset...]
            for code in codes {
                if rest.starts(with: code) {
                    let end = offset + code.count
                    // A typed apostrophe forces a syllable to end here: xi'an can be 西安,
                    // while the single reading xian cannot run across that separator.
                    let hasBoundary = scheme == .fullPinyin && end < keys.count && keys[end] == "'"
                    reached.insert(hasBoundary ? end + 1 : end)
                } else if code.starts(with: rest) {
                    // The keys end inside this syllable: it is still being typed.
                    reached.insert(keys.count)
                }
            }
        }
        return reached.isEmpty ? nil : reached
    }

    /// Text the IME actually committed at the original caret. A different edit, raw spelling,
    /// or extra committed characters must never become the range we replace.
    func committedCandidate(in live: String, after original: String) -> String? {
        let limit = min(keys.count, live.count)
        guard limit > 0 else { return nil }
        for length in 1...limit {
            let prefix = live.dropLast(length)
            let shifted = live.utf16.count == FocusedInputSnapshot.textWindowUTF16 && original.hasSuffix(prefix)
            let matchesAnchor = prefix == original || shifted
            guard matchesAnchor else { continue }
            let candidate = String(live.suffix(length))
            if explainedPrefixLength(of: candidate) == length { return candidate }
        }
        return nil
    }

    /// How many leading characters of `text` explain every key, or nil when `text` does not. With
    /// Shuangpin keys `nih`, `你好吗` gives 2: 你 takes `ni` and 好 (`hk`) starts with the last `h`.
    func explainedPrefixLength(of text: String) -> Int? {
        var offsets: Set<Int> = [0]
        var count = 0
        for character in text {
            guard let next = advance(offsets, over: character) else { return nil }
            offsets = next
            count += 1
            if offsets.contains(keys.count) { return count }
        }
        return nil
    }
}
