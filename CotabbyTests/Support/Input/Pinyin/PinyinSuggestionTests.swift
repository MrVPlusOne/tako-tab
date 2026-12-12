import XCTest
@testable import Cotabby

/// The pure parts of pinyin suggestions: syllable keys per scheme, the key matcher, the key tracker,
/// the byte-level reading constraint and the reading search with a scripted scorer.
final class PinyinSuggestionTests: XCTestCase {
    /// A small table so the tests do not depend on the bundled resource.
    private let readings = PinyinReadings(text: """
    中\tzhong
    文\twen
    重\tzhong,chong,tong
    先\txian
    西\txi
    安\tan
    窗\tchuang
    爱\tai
    绿\tlv,lu
    学\txue
    英\tying
    种\tzhong
    """)

    /// Sogou's published chart: zh/ch/sh on V/I/U, ing on `;`, a syllable without an initial is O
    /// plus its final's key.
    func testCommittedCandidateMustCoverEveryKeyAndPreserveTheOriginalText() {
        let matcher = PinyinKeyMatcher(keys: "vide", scheme: .sogouShuangpin)
        XCTAssertEqual(matcher.committedCandidate(in: "答复是值得", after: "答复是"), "值得")
        XCTAssertNil(matcher.committedCandidate(in: "答复是vi'de", after: "答复是"))
        XCTAssertNil(matcher.committedCandidate(in: "答复是值得值得", after: "答复是"))
        XCTAssertNil(matcher.committedCandidate(in: "标题是值得", after: "答复是"))
    }

    func testSogouShuangpinKeys() {
        let keys = { PinyinScheme.sogouShuangpin.keys(forSyllable: $0) }
        XCTAssertEqual(keys("chuang"), "id")
        XCTAssertEqual(keys("zhong"), "vs")
        XCTAssertEqual(keys("wen"), "wf")
        XCTAssertEqual(keys("an"), "oj")
        XCTAssertEqual(keys("ai"), "ol")
        XCTAssertEqual(keys("lv"), "ly")
        XCTAssertEqual(keys("xue"), "xt")
        XCTAssertEqual(keys("ying"), "y;")
        XCTAssertNil(keys("ng"), "interjections have no Shuangpin spelling")
        XCTAssertEqual(PinyinScheme.fullPinyin.keys(forSyllable: "zhong"), "zhong")
    }

    func testTheBundledReadingsTableLoads() {
        XCTAssertFalse(PinyinReadings.shared.isEmpty)
        XCTAssertEqual(Set(PinyinReadings.shared.readings(of: "重")), ["zhong", "chong"])
    }

    /// A key sequence is explained by whole syllables and a last syllable still being typed, and a
    /// polyphone matches any of its readings.
    func testMatcherExplainsKeysWithAPartialLastSyllable() {
        let shuangpin = PinyinKeyMatcher(keys: "vsw", scheme: .sogouShuangpin, readings: readings)
        XCTAssertEqual(shuangpin.explainedPrefixLength(of: "中文"), 2)
        XCTAssertNil(shuangpin.explainedPrefixLength(of: "爱文"))
        XCTAssertEqual(PinyinKeyMatcher(keys: "is", scheme: .sogouShuangpin, readings: readings)
            .explainedPrefixLength(of: "重"), 1, "重 read chong")
        let full = PinyinKeyMatcher(keys: "xian", scheme: .fullPinyin, readings: readings)
        XCTAssertEqual(full.explainedPrefixLength(of: "先"), 1)
        XCTAssertEqual(full.explainedPrefixLength(of: "西安"), 2, "one syllable or two")
        XCTAssertNil(full.explainedPrefixLength(of: "abc"))
    }

    func testFullPinyinApostropheSeparatesSyllablesAndIsNotCompositionEvidence() {
        var composition = PinyinComposition()
        for key in "xi'an" {
            XCTAssertEqual(composition.apply(kind: .textMutation, keyCode: 0, characters: String(key), scheme: .fullPinyin), .keys)
        }
        let matcher = PinyinKeyMatcher(keys: composition.keys, scheme: .fullPinyin, readings: readings)
        XCTAssertEqual(matcher.explainedPrefixLength(of: "西安"), 2)
        XCTAssertNil(matcher.explainedPrefixLength(of: "先"))
        XCTAssertFalse(composition.matchesEcho(in: "去xi'an", after: "去", candidateVisible: false))
        XCTAssertTrue(composition.matchesEcho(in: "去xi’an", after: "去", candidateVisible: true))
        XCTAssertFalse(PinyinInputSources.isPinyin(sourceID: "com.apple.inputmethod.SCIM", inputModeID: "com.apple.inputmethod.SCIM.WBX"))
    }

    func testShuangpinEchoRequiresSeparatorsAtWholeSyllables() {
        var composition = PinyinComposition()
        for letter in "nxx" { _ = apply(&composition, String(letter)) }
        XCTAssertNil(composition.visibleSpelling(in: "请pn'xx", after: "请p", candidateVisible: true))
        XCTAssertNil(composition.visibleSpelling(in: "请pn’xx", after: "请p", candidateVisible: true))
        XCTAssertEqual(composition.visibleSpelling(in: "nx’x", after: "", candidateVisible: false), "nx’x")
        let matcher = PinyinKeyMatcher(keys: "pnxx", scheme: .sogouShuangpin)
        XCTAssertEqual(matcher.explainedPrefixLength(of: "拼写"), 2)
        XCTAssertNil(matcher.explainedPrefixLength(of: "颞叶"))
    }

    func testCompositionFollowsTheKeys() {
        var composition = PinyinComposition()
        XCTAssertEqual(apply(&composition, ";"), .none, "a semicolon does not start a composition")
        XCTAssertEqual(apply(&composition, "y"), .keys)
        XCTAssertEqual(apply(&composition, ";"), .keys, "ing is on ; in Sogou Shuangpin")
        XCTAssertEqual(composition.keys, "y;")
        XCTAssertEqual(apply(&composition, "", keyCode: 51), .keys)
        XCTAssertEqual(apply(&composition, "", keyCode: 51), .ended(.emptied))
        XCTAssertEqual(apply(&composition, "v"), .keys)
        XCTAssertEqual(apply(&composition, " ", keyCode: 49), .ended(.pickedCandidate))
        XCTAssertEqual(apply(&composition, "V"), .none, "an uppercase letter is not a pinyin key")
        XCTAssertEqual(apply(&composition, "x"), .keys)
        XCTAssertEqual(apply(&composition, "", kind: .dismissal, keyCode: 53), .ended(.cancelled))
        var full = PinyinComposition()
        _ = full.apply(kind: .textMutation, keyCode: 0, characters: "x", scheme: .fullPinyin)
        XCTAssertEqual(full.apply(kind: .textMutation, keyCode: 41, characters: ";", scheme: .fullPinyin), .ended(.other))
    }

    /// A character split across byte-level tokens is checked once it is whole; healed bytes come
    /// first; the English reading allows one leading space.
    func testConstraintChecksDecodedBytes() throws {
        let matcher = PinyinKeyMatcher(keys: "vsw", scheme: .sogouShuangpin, readings: readings)
        let zhong = Array("中".utf8)
        var constraint = PinyinReadingConstraint(reading: .chinese, matcher: matcher, literal: Array(" ".utf8))
        constraint = try XCTUnwrap(constraint.feeding(Array(" ".utf8)))
        constraint = try XCTUnwrap(constraint.feeding(Array(zhong[0..<2])), "an incomplete character waits")
        XCTAssertFalse(constraint.isSatisfied)
        constraint = try XCTUnwrap(constraint.feeding([zhong[2]] + Array("文化".utf8)))
        XCTAssertTrue(constraint.isSatisfied)
        XCTAssertEqual(constraint.matched, "中文")
        XCTAssertNil(PinyinReadingConstraint(reading: .chinese, matcher: matcher, literal: []).feeding(Array("爱".utf8)))
        XCTAssertNil(PinyinReadingConstraint(reading: .chinese, matcher: matcher, literal: []).feeding([]))

        let english = PinyinReadingConstraint(reading: .english, matcher: PinyinKeyMatcher(keys: "mark", scheme: .fullPinyin,
                                                                                            readings: readings), literal: [])
        let marked = try XCTUnwrap(english.feeding(Array(" Markdown".utf8)))
        XCTAssertTrue(marked.isSatisfied)
        XCTAssertEqual(marked.matched, "Mark")
        XCTAssertNil(english.feeding(Array("  mark".utf8)), "one space at most")
    }

    /// The search keeps the likelier reading, scored over the full distribution.
    func testSearchPicksTheLikelierReading() throws {
        let tokens: [Int32: String] = [1: "中", 2: "文", 3: "种", 4: " vs", 5: "!"]
        // After nothing: 中 likely, 种 less so; after 中: 文.
        let table: [[Int32]: [(Int32, Float)]] = [
            []: [(1, -0.5), (3, -2), (4, -6), (5, -1)],
            [1]: [(2, -0.2), (5, -1)],
            [3]: [(2, -3)]
        ]
        let scorer: ([Int32], PinyinReadingConstraint) -> [PinyinReadingSearch.ScoredToken] = { path, _ in
            (table[path] ?? []).map { PinyinReadingSearch.ScoredToken(token: $0.0, bytes: Array(tokens[$0.0]!.utf8), logprob: $0.1) }
        }
        let result = try XCTUnwrap(PinyinReadingSearch.best(keys: "vsw", scheme: .sogouShuangpin, literal: [],
                                                             readings: readings, scorer: scorer))
        XCTAssertEqual(result.reading, .chinese)
        XCTAssertEqual(result.matched, "中文")
        XCTAssertEqual(result.tokens, [1, 2])
        XCTAssertEqual(result.logprob, -0.7, accuracy: 0.0001)
        XCTAssertNil(PinyinReadingSearch.best(keys: "ol", scheme: .sogouShuangpin, literal: [], readings: readings,
                                              scorer: scorer), "nothing consistent: no suggestion")
    }

    func testGeneratedSuggestionsUseModernPolyphoneReadings() {
        let first = PinyinKeyMatcher(keys: "jm", scheme: .sogouShuangpin)
        XCTAssertNil(first.explainedPrefixLength(of: "咸"))
        XCTAssertNil(first.explainedPrefixLength(of: "前"))
        XCTAssertNil(PinyinKeyMatcher(keys: "yi", scheme: .sogouShuangpin).explainedPrefixLength(of: "儗"))
        XCTAssertEqual(first.explainedPrefixLength(of: "检"), 1)
        XCTAssertEqual(PinyinKeyMatcher(keys: "hh", scheme: .sogouShuangpin).explainedPrefixLength(of: "行"), 1)
        XCTAssertEqual(PinyinKeyMatcher(keys: "x;", scheme: .sogouShuangpin).explainedPrefixLength(of: "行"), 1)
    }

    func testFourShuangpinSyllablesKeepAWholeCharacterBelowTheByteLeaders() throws {
        let keys = "jmiayixw"
        var composition = PinyinComposition()
        for key in keys {
            _ = composition.apply(kind: .textMutation, keyCode: 0, characters: String(key), scheme: .sogouShuangpin)
        }
        XCTAssertEqual(composition.keys, keys)
        XCTAssertEqual(composition.visibleSpelling(in: "正文jm'ia'yi'xw", after: "正文", candidateVisible: false), "jm'ia'yi'xw")
        typealias Token = PinyinReadingSearch.ScoredToken
        let root = (0..<4).map { Token(token: Int32($0), bytes: [UInt8(0xe4 + $0)], logprob: -4) }
            + [Token(token: 245, bytes: Array("检".utf8), logprob: -8.12)]
        let words = ["查", "一", "下"]
        let result = PinyinReadingSearch.best(keys: keys, scheme: .sogouShuangpin, literal: []) { path, _ in
            if path.isEmpty { return root }
            guard path.first == 245, path.count <= words.count else { return [] }
            return [Token(token: Int32(245 + path.count), bytes: Array(words[path.count - 1].utf8), logprob: -0.5)]
        }
        XCTAssertEqual(try XCTUnwrap(result).matched, "检查一下")
    }

    func testVocabularyMaskChecksWholeTokensAndOnlyAllowsCompletableSplitBytes() {
        let readings = PinyinReadings(text: "检\tjian\n查\tcha\n一\tyi\n下\txia\n")
        let matcher = PinyinKeyMatcher(keys: "jmiayixw", scheme: .sogouShuangpin, readings: readings)
        let state = PinyinReadingConstraint(reading: .chinese, matcher: matcher, literal: [])
        let word = Array("检".utf8)
        let pieces = [Array("检查一下。".utf8), Array("检错".utf8), word, [word[0]], [0xf0], Array("检".utf8) + [0xff]]
        let masks = PinyinReadingSearch.Masks()
        let mask = masks.mask(for: state) { prefixes in
            XCTAssertTrue(prefixes.contains(word))
            // A superset is deliberate: the full token must pass the constraint, including
            // any second character and whether its last UTF-8 bytes can finish a legal character.
            var packed: [UInt8] = [], ends: [Int32] = []
            for piece in pieces { packed += piece; ends.append(Int32(packed.count)) }
            return .init(ids: Array(0..<Int32(pieces.count)), ends: ends, bytes: packed)
        }
        XCTAssertEqual(mask, [0, 2, 3])
        XCTAssertEqual(masks.mask(for: state) { _ in XCTFail("mask must be reused"); return .init(ids: [], ends: [], bytes: []) }, mask)
    }

    func testLikeliestWordCanStartWithTheSixthLegalByteFragment() throws {
        typealias Token = PinyinReadingSearch.ScoredToken
        let decoys = [[0xe6], [0xe5, 0x93], [0xe7], [0xe5], [0xe7, 0xa9]]
        let split = Array("拼".utf8)
        let root = decoys.enumerated().map { index, bytes in
            Token(token: Int32(index), bytes: bytes.map(UInt8.init), logprob: -1.0 - Float(index) * 0.2)
        } + [Token(token: 5, bytes: Array(split.prefix(2)), logprob: -2.5),
             Token(token: 6, bytes: Array("品".utf8), logprob: -4)]
        let result = try XCTUnwrap(PinyinReadingSearch.best(keys: "pnyn", scheme: .sogouShuangpin, literal: []) { path, _ in
            switch path {
            case []: root
            case [5]: [Token(token: 7, bytes: Array(split.suffix(1)), logprob: -1)]
            case [5, 7]: [Token(token: 8, bytes: Array("音".utf8), logprob: -1)]
            case [6]: [Token(token: 9, bytes: Array("引".utf8), logprob: -3)]
            default: []
            }
        })
        XCTAssertEqual(result.matched, "拼音")
    }

    func testSplitHanCharacterMustClearTheJointProbabilityFloor() {
        typealias Token = PinyinReadingSearch.ScoredToken
        let bytes = Array("检".utf8)
        let limits = PinyinReadingSearch.Limits(beamWidth: 4, minimumLogprob: -3)
        func search(byteCost: Float) -> String? {
            PinyinReadingSearch.best(keys: "jm", scheme: .sogouShuangpin, literal: [], limits: limits) { path, _ in
                if path.isEmpty {
                    return [Token(token: 1, bytes: [bytes[0]], logprob: -1), Token(token: 2, bytes: [0x20], logprob: -2),
                            Token(token: 3, bytes: [0x21], logprob: -3)]
                }
                guard path[0] == 1, path.count < bytes.count else { return [] }
                return [Token(token: Int32(10 + path.count), bytes: [bytes[path.count]], logprob: byteCost)]
            }?.matched
        }
        XCTAssertEqual(search(byteCost: -0.5), "检")
        XCTAssertNil(search(byteCost: -2))
    }

    func testOfferStaysWhileItStillFitsTheKeys() {
        let output = PinyinSuggestionOutput(reading: .chinese, matched: "中文", text: "中文输入法", logprob: -1, decodedTokens: 3)
        let offer = PinyinOffer(keys: "vs", output: output, caretRect: .zero)
        XCTAssertNotNil(SuggestionCoordinator.pinyinAcceptancePrefix(offer, keys: "vsw", scheme: .sogouShuangpin))
        XCTAssertNil(SuggestionCoordinator.pinyinAcceptancePrefix(offer, keys: "vsx", scheme: .sogouShuangpin), "文 is not x")
        XCTAssertNil(SuggestionCoordinator.pinyinAcceptancePrefix(offer, keys: "v", scheme: .sogouShuangpin), "a removed key")
        let english = PinyinSuggestionOutput(reading: .english, matched: "upd", text: " update the", logprob: -1, decodedTokens: 2)
        let englishOffer = PinyinOffer(keys: "upd", output: english, caretRect: .zero)
        XCTAssertEqual(SuggestionCoordinator.pinyinAcceptancePrefix(englishOffer, keys: "upda", scheme: .fullPinyin), "update ")
        XCTAssertNil(SuggestionCoordinator.pinyinAcceptancePrefix(englishOffer, keys: "updo", scheme: .fullPinyin))
        XCTAssertEqual(SuggestionCoordinator.pinyinDisplayText(english), "update the")
    }

    func testPinyinTabCoversAllKeysAndEndsAtAnOrdinaryUnitBoundary() {
        let output = PinyinSuggestionOutput(reading: .chinese, matched: "试试", text: "试试，但是还有别的办法",
                                           logprob: -1, decodedTokens: 2)
        let offer = PinyinOffer(keys: "uiui", output: output, caretRect: .zero)
        XCTAssertEqual(SuggestionCoordinator.pinyinAcceptancePrefix(offer, keys: "uiui", scheme: .sogouShuangpin), "试试，")
        XCTAssertEqual(SuggestionUnits.prefix(in: "one two three", covering: 6), "one two ")
    }

    /// In Sogou Shuangpin `;` is a key of the composition (ing), not punctuation that ends it.
    func testSemicolonComposesInShuangpin() {
        var composition = InputMethodComposition()
        composition.pinyinScheme = .sogouShuangpin
        XCTAssertEqual(composition.role(of: .textMutation, keyCode: 0, characters: "y", composingSourceActive: true), .composes)
        XCTAssertEqual(composition.role(of: .textMutation, keyCode: 41, characters: ";", composingSourceActive: true), .composes)
        XCTAssertTrue(composition.isComposing)
    }

    /// Only a Latin word or number at the caret is healed: after Chinese, punctuation, a line break or
    /// an empty field the healed bytes would have to come before the reading, and nothing would fit.
    func testHealingOnlyContinuesALatinWord() {
        let heals = { LlamaSuggestionEngine.pinyinHealsPromptEnd(precedingText: $0) }
        XCTAssertTrue(heals("I pushed an upd"))
        XCTAssertTrue(heals("version 2"))
        XCTAssertFalse(heals("好的，让我来"))
        XCTAssertFalse(heals("好的，"))
        XCTAssertFalse(heals("Hello "))
        XCTAssertFalse(heals("line\n"))
        XCTAssertFalse(heals(""))
    }

    private func apply(
        _ composition: inout PinyinComposition, _ characters: String, kind: CapturedInputEvent.Kind = .textMutation,
        keyCode: CGKeyCode = 0
    ) -> PinyinComposition.Change {
        composition.apply(kind: kind, keyCode: keyCode, characters: characters, scheme: .sogouShuangpin)
    }
}
