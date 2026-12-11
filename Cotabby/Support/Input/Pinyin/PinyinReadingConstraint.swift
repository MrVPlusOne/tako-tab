import Foundation

/// File overview:
/// The constraint a pinyin suggestion's output must meet, checked on decoded bytes, one token at a
/// time, during `PinyinReadingSearch`.
///
/// A path's output has three stages: first the bytes token healing took off the prompt's end
/// (`literal`), then text that explains every typed key under one reading, then anything. The
/// Chinese reading explains the keys with Chinese characters (`PinyinKeyMatcher`); the English
/// reading continues with the keys themselves as letters (case-insensitive), optionally after one
/// space, which is how the writer would have typed an English word.
///
/// The check runs on bytes, never on assumptions about tokens: a token's bytes are appended to the
/// bytes so far and every character they complete is checked, while an incomplete UTF-8 character
/// waits for the next token. So a Chinese character the tokenizer splits over byte-level tokens (as
/// Granite does) is handled like one in a single token.
///
/// Pure value; each search path holds its own.
nonisolated struct PinyinReadingConstraint: Sendable {
    enum Reading: String, Sendable {
        case chinese
        case english
    }

    let reading: Reading
    let matcher: PinyinKeyMatcher
    private var literal: [UInt8]
    private var pending: [UInt8] = []
    private var offsets: Set<Int> = [0]
    private var startedEnglish = false
    /// The text that explains the keys (Chinese characters, or the English letters).
    private(set) var matched = ""
    /// Whether every key is explained; the rest of the output is free.
    private(set) var isSatisfied = false

    init(reading: Reading, matcher: PinyinKeyMatcher, literal: [UInt8]) {
        self.reading = reading
        self.matcher = matcher
        self.literal = literal
    }

    /// The constraint after a token's bytes, or nil when they break it. A token with no text (end of
    /// text, control tokens) never helps explain the keys.
    func feeding(_ bytes: [UInt8]) -> PinyinReadingConstraint? {
        guard !bytes.isEmpty else { return nil }
        var next = self
        var buffer = pending + bytes
        while !buffer.isEmpty, !next.isSatisfied {
            if !next.literal.isEmpty {
                guard buffer[0] == next.literal[0] else { return nil }
                buffer.removeFirst()
                next.literal.removeFirst()
                continue
            }
            guard let (character, length) = Self.firstCharacter(of: buffer) else {
                // An incomplete character: valid so far only if it can still become one.
                guard Self.isValidIncompletePrefix(buffer) else { return nil }
                next.pending = buffer
                return next
            }
            buffer.removeFirst(length)
            guard next.accept(character) else { return nil }
        }
        next.pending = []
        return next
    }

    private mutating func accept(_ character: Character) -> Bool {
        switch reading {
        case .english:
            if !startedEnglish, character == " " {
                startedEnglish = true
                return true
            }
            startedEnglish = true
            let index = matched.count
            guard index < matcher.keys.count,
                  character.lowercased() == String(matcher.keys[index]).lowercased() else { return false }
            matched.append(character)
            isSatisfied = matched.count == matcher.keys.count
            return true
        case .chinese:
            guard let next = matcher.advance(offsets, over: character) else { return false }
            offsets = next
            matched.append(character)
            isSatisfied = next.contains(matcher.keys.count)
            return true
        }
    }

    /// The first whole UTF-8 character of `bytes` and its byte length, or nil when `bytes` starts
    /// with an incomplete or invalid one.
    private static func firstCharacter(of bytes: [UInt8]) -> (Character, Int)? {
        let lead = bytes[0]
        let length = lead < 0x80 ? 1 : lead >> 5 == 0b110 ? 2 : lead >> 4 == 0b1110 ? 3 : lead >> 3 == 0b11110 ? 4 : 0
        guard length > 0, bytes.count >= length,
              let text = String(bytes: bytes[0..<length], encoding: .utf8), let character = text.first else { return nil }
        return (character, length)
    }

    private static func isValidIncompletePrefix(_ bytes: [UInt8]) -> Bool {
        let lead = bytes[0]
        let length = lead >> 5 == 0b110 ? 2 : lead >> 4 == 0b1110 ? 3 : lead >> 3 == 0b11110 ? 4 : 0
        return length > bytes.count && bytes.dropFirst().allSatisfy { $0 >> 6 == 0b10 }
    }
}
