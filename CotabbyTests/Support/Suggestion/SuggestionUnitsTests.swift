import XCTest
@testable import Cotabby

/// The unit rules every part of the suggestion pipeline shares (`SuggestionUnits`). The Tab and
/// phrase units have their own suites (`SuggestionWordAcceptanceTests`, `SuggestionPhraseAcceptanceTests`).
final class SuggestionUnitsTests: XCTestCase {
    func test_hiddenTrailingFragmentWaitsForItsBoundaryBeforeBeingBuffered() {
        XCTAssertEqual(buffered("world ag"), "world ")
        XCTAssertEqual(buffered("world again tom"), "world again ")
        XCTAssertEqual(buffered("world again\n  tom"), "world again\n  ")
        XCTAssertEqual(buffered("world ag\t"), "world ag\t")
    }

    func test_punctuationCompletesHiddenWordsWithoutNeedingWhitespace() {
        for text in ["world again.", "world again,", "world again!", "world (again)",
                     "world \"again\"", "world 'again'", "world ‘again’"] {
            XCTAssertEqual(buffered(text), text)
        }
    }

    func test_lexicalConnectorsAndIdentifiersDoNotCompleteHiddenTokens() {
        for token in ["don't", "don'", "state-of-the-art", "state-", "item_2", "42", "(ag"] {
            XCTAssertEqual(buffered("world " + token), "world ", token)
        }
    }

    func test_visibleCharactersAndWhitespaceSurviveBufferTrimming() {
        XCTAssertEqual(SuggestionUnits.settled("world ag", keepingAtLeast: 7), "world a")
        XCTAssertEqual(SuggestionUnits.settled("world ag", keepingAtLeast: 8), "world ag")
        XCTAssertEqual(SuggestionUnits.settled("world ag", keepingAtLeast: 99), "world ag")
        XCTAssertEqual(SuggestionUnits.settled("world ag", keepingAtLeast: -1), "world ")
        XCTAssertEqual(SuggestionUnits.settled("  ag", keepingAtLeast: 0), "  ")
        XCTAssertEqual(SuggestionUnits.settled("", keepingAtLeast: 0), "")
    }

    func test_bufferBoundariesCountUserCharactersRatherThanUTF16Units() {
        let visible = "🐈 café"
        XCTAssertEqual(SuggestionUnits.settled(visible + " cafe\u{301}",
            keepingAtLeast: visible.count), visible + " ")
        XCTAssertEqual(SuggestionUnits.settled("你好世界", keepingAtLeast: 2), "你好")
    }

    private func buffered(_ text: String) -> String {
        SuggestionUnits.settled(text, keepingAtLeast: "world".count)
    }

    func test_unitsJoinBackToTheText() {
        for text in [" world, and then", "you? Yes", "个模型，然后把这个模型上传到", "  ", "", "資料、内容。"] {
            XCTAssertEqual(SuggestionUnits.all(in: text).joined(), text)
        }
        XCTAssertEqual(SuggestionUnits.all(in: "个模型，然后把这个模型上传到"), ["个", "模型", "，然后", "把", "这个", "模型", "上传", "到"])
    }

    func testCommaAndMixedScriptBoundariesPreserveTheRemainder() {
        for (text, first) in [("结果，看看", "结果"), ("上下文,然后", "上下文"),
                              ("cache命中后", "cache"), ("cache，看看", "cache"),
                              ("cache,看看", "cache"), ("UTF-8编码", "UTF-8"),
                              ("，cache再查", "，cache"), ("v2.1版本", "v2.1")] {
            XCTAssertEqual(SuggestionUnits.next(in: text), first)
            XCTAssertEqual(SuggestionUnits.all(in: text).joined(), text)
        }
        XCTAssertEqual(SuggestionUnits.all(in: "结果，cache命中"), ["结果", "，cache", "命中"])
        XCTAssertEqual(SuggestionUnits.next(in: "结果，"), "结果")
        XCTAssertEqual(SuggestionUnits.next(in: "，"), "，")
        XCTAssertEqual(SuggestionUnits.next(in: "report, and"), "report, ")
    }

    func testSpacelessPunctuationWithoutAnICUWordStillAdvances() {
        for text in ["・", "･", "々"] {
            XCTAssertEqual(SuggestionUnits.next(in: text), text)
        }
    }

    /// A word is complete once something follows it; Chinese splits into words without spaces.
    func test_firstUnitIsCompleteOnceSomethingFollowsIt() {
        XCTAssertFalse(SuggestionUnits.hasCompleteFirstUnit(" wor"))
        XCTAssertTrue(SuggestionUnits.hasCompleteFirstUnit(" world "))
        XCTAssertTrue(SuggestionUnits.hasCompleteFirstUnit(" world."))
        XCTAssertTrue(SuggestionUnits.hasCompleteFirstUnit("个模"))
        XCTAssertFalse(SuggestionUnits.hasCompleteFirstUnit("模型"))
        XCTAssertFalse(SuggestionUnits.hasCompleteFirstUnit("   "))
        XCTAssertTrue(SuggestionUnits.hasCompleteFirstUnit("world "), "the space that ends it is in the unit")
        XCTAssertTrue(SuggestionUnits.hasCompleteFirstUnit("world,"))
        XCTAssertFalse(SuggestionUnits.hasCompleteFirstUnit("world"))
    }

    /// One script table for every rule: Chinese, Japanese, Korean and the Southeast Asian scripts
    /// written without spaces; Latin, Cyrillic and digits are not.
    func test_spacelessScripts() {
        for character: Character in ["个", "の", "カ", "ｶ", "한", "ไ", "ກ", "ក", "က", "𠀀"] {
            XCTAssertTrue(SuggestionUnits.isSpaceless(character), "\(character)")
        }
        for character: Character in ["a", "é", "я", "1", "，", " "] {
            XCTAssertFalse(SuggestionUnits.isSpaceless(character), "\(character)")
        }
    }

    /// History features count and match words; Chinese splits into its words, punctuation stays
    /// with a word, and text in other scripts comes back whole.
    func test_wordsInChunkSplitsOnlyScriptsWithoutSpaces() {
        let words = { (chunk: String) in SuggestionUnits.words(inChunk: Substring(chunk)).map(String.init) }
        XCTAssertEqual(words("regards,"), ["regards,"])
        XCTAssertEqual(words("rc-3465"), ["rc-3465"])
        XCTAssertEqual(words("我们明天用Gemma跑一下。"), ["我们", "明天", "用", "Gemma", "跑", "一下。"])
        XCTAssertEqual(words("好的，明天"), ["好", "的，", "明天"])
        XCTAssertEqual(words("（测试）"), ["（测试）"])
        XCTAssertEqual(words("rc-3465的问题"), ["rc-3465", "的", "问题"])
        for chunk in ["我们明天用Gemma跑一下。", "（测试）", "，", "这个PR没问题！"] {
            XCTAssertEqual(words(chunk).joined(), chunk)
        }
    }

    /// The words are slices of the text passed in, also when it is part of a longer string.
    func test_wordsInChunkOfASubstring() {
        let text = "Hi 我们明天见 bye"
        let chunk = text.split(separator: " ")[1]
        XCTAssertEqual(SuggestionUnits.words(inChunk: chunk).map(String.init), ["我们", "明天", "见"])
    }
}
