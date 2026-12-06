import AppKit
import XCTest
@testable import Cotabby

/// Tests for the active suggestion session value: how much of a prediction is consumed, which part
/// is offered next, and when a session may be extended. Small rules, but the coordinator slices
/// every accepted chunk through them, so an off-by-one here inserts the wrong text.
final class ActiveSuggestionSessionTests: XCTestCase {
    func test_activeSuggestionSession_clampsConsumedCountAndSlicesByCharacters() {
        let overConsumed = CotabbyTestFixtures.activeSession(fullText: "hello", consumedCharacterCount: 99)
        XCTAssertEqual(overConsumed.acceptedText, "hello")
        XCTAssertEqual(overConsumed.remainingText, "")
        XCTAssertTrue(overConsumed.isExhausted)

        // A negative count (e.g. a stale reconciliation delta) must clamp to the start, not index
        // before the string.
        let underConsumed = CotabbyTestFixtures.activeSession(fullText: "hello", consumedCharacterCount: -4)
        XCTAssertEqual(underConsumed.consumedCharacterCount, 0)
        XCTAssertEqual(underConsumed.remainingText, "hello")
    }

    func test_activeSuggestionSession_advancingByNegativeCountIsANoOp() {
        let session = CotabbyTestFixtures.activeSession(fullText: "hello", consumedCharacterCount: 2)

        XCTAssertEqual(session.advancing(by: -3).consumedCharacterCount, 2)
    }

    func test_activeSuggestionSession_whitespaceOnlyTailCountsAsExhausted() {
        // Ghost spaces are visually confusing, so a tail of only whitespace ends the session.
        let session = CotabbyTestFixtures.activeSession(fullText: "hello \n ", consumedCharacterCount: 5)

        XCTAssertTrue(session.isExhausted)
    }

    func test_activeSuggestionSession_clampsInitialVisibleBoundaryToTheText() {
        let session = ActiveSuggestionSession(
            baseContext: CotabbyTestFixtures.focusedInputContext(),
            fullText: "abc",
            initialVisibleCharacterCount: 99,
            latency: 0
        )

        XCTAssertEqual(session.initialVisibleCharacterCount, 3)
        XCTAssertEqual(session.remainingText, "abc")
        XCTAssertEqual(session.predictedRemainingText, "abc")
    }

    func test_activeSuggestionSession_retainsFollowingWordsBehindAnInitialWordEnding() {
        let session = ActiveSuggestionSession(
            baseContext: CotabbyTestFixtures.focusedInputContext(precedingText: "Build a flux"),
            fullText: "beam for the device",
            initialVisibleCharacterCount: 4,
            latency: 0.05
        )

        XCTAssertEqual(session.remainingText, "beam")
        XCTAssertEqual(session.predictedRemainingText, "beam for the device")

        let partlyTyped = session.advancing(by: 2)
        XCTAssertEqual(partlyTyped.remainingText, "am")
        XCTAssertEqual(partlyTyped.predictedRemainingText, "am for the device")

        let completedWord = partlyTyped.advancing(by: 2)
        XCTAssertEqual(completedWord.remainingText, " for the device")
        XCTAssertEqual(completedWord.predictedRemainingText, " for the device")
        XCTAssertFalse(completedWord.isExhausted)
        XCTAssertEqual(completedWord.baseContext, session.baseContext)
    }

    func test_activeSuggestionSession_oneWordPresentationRollsThroughTheSamePrediction() {
        var session = ActiveSuggestionSession(
            baseContext: CotabbyTestFixtures.focusedInputContext(),
            fullText: " hello world again",
            length: SuggestionLength(tokenLimit: 1),
            latency: 0.05
        )

        for expectedOffer in [" hello", " world", " again"] {
            XCTAssertEqual(session.remainingText, expectedOffer)
            XCTAssertFalse(session.isExhausted)
            session = session.advancing(by: expectedOffer.count)
        }
        XCTAssertTrue(session.isExhausted)
        XCTAssertEqual(session.remainingText, "")
    }

    func test_activeSuggestionSession_initialBoundaryCountsGraphemes() {
        let session = ActiveSuggestionSession(
            baseContext: CotabbyTestFixtures.focusedInputContext(),
            fullText: "é👩🏽‍💻 next",
            initialVisibleCharacterCount: 2,
            latency: 0
        )

        XCTAssertEqual(session.remainingText, "é👩🏽‍💻")
        XCTAssertEqual(session.advancing(by: 1).remainingText, "👩🏽‍💻")
        XCTAssertEqual(session.withConsumedCharacters(2).remainingText, " next")
    }

    func test_activeSuggestionSession_extensionPreservesPresentationAndConsumedPosition() throws {
        let session = ActiveSuggestionSession(
            baseContext: CotabbyTestFixtures.focusedInputContext(),
            fullText: "hello",
            initialVisibleCharacterCount: 5,
            length: SuggestionLength(tokenLimit: 1),
            consumedCharacterCount: 2,
            latency: 0.05
        )
        let extended = try XCTUnwrap(session.extendingPrediction(to: "hello world again"))

        XCTAssertEqual(extended.consumedCharacterCount, 2)
        XCTAssertEqual(extended.remainingText, "llo")
        XCTAssertEqual(extended.predictedRemainingText, "llo world again")
        XCTAssertEqual(extended.advancing(by: 3).remainingText, " world")
        XCTAssertEqual(extended.latency, session.latency)
        XCTAssertNil(session.extendingPrediction(to: "help instead"))
    }

    func test_activeSuggestionSession_unrestrictedExtensionImmediatelyOffersTheWholeTail() throws {
        let session = ActiveSuggestionSession(
            baseContext: CotabbyTestFixtures.focusedInputContext(),
            fullText: "hello",
            latency: 0
        )

        XCTAssertEqual(try XCTUnwrap(session.extendingPrediction(to: "hello world")).remainingText, "hello world")
    }

    func test_activeSuggestionSession_correctionsNeverExtend() {
        // A correction commits as a whole-word replacement; streaming extra text onto it would turn
        // the replacement into a forward continuation.
        let correction = ActiveSuggestionSession(
            baseContext: CotabbyTestFixtures.focusedInputContext(precedingText: "teh"),
            fullText: "the",
            latency: 0,
            kind: .correction(typoWord: "teh")
        )

        XCTAssertNil(correction.extendingPrediction(to: "the end"))
        XCTAssertEqual(correction.advancing(by: 1).kind, .correction(typoWord: "teh"))
    }

    /// A refill appends to an open buffer: the half word at its end shows once the refill completes
    /// it, the words already shown stay as they were, and a closed buffer shows its last word.
    func test_activeSuggestionSession_refillRevealsTheHeldBackWordWithoutChangingShownOnes() throws {
        let session = ActiveSuggestionSession(
            baseContext: CotabbyTestFixtures.focusedInputContext(),
            fullText: " see you tom",
            length: SuggestionLength(tokenLimit: 6),
            tokens: [unit(4), unit(4), unit(4)],
            isOpen: true,
            latency: 0
        )
        XCTAssertEqual(session.remainingText, " see you")
        XCTAssertEqual(session.tokensAheadOfCaret, 3)
        XCTAssertEqual(session.advancing(by: 4).tokensAheadOfCaret, 2)

        let refilled = try XCTUnwrap(session.extendingPrediction(
            to: " see you tomorrow at noon", addedTokens: [unit(5), unit(3), unit(5)], isOpen: false
        ))
        XCTAssertEqual(refilled.remainingText, " see you tomorrow at noon")
        XCTAssertEqual(refilled.tokens.count, 6)
        XCTAssertEqual(refilled.advancing(by: 4).remainingText, " you tomorrow at noon")
    }

    /// An open buffer consumed up to its held-back half word has nothing left to offer, so the
    /// session ends and a fresh request takes over instead of a ghost of half a word.
    func test_activeSuggestionSession_openBufferWithOnlyAHalfWordLeftIsExhausted() {
        let session = ActiveSuggestionSession(
            baseContext: CotabbyTestFixtures.focusedInputContext(),
            fullText: " see tom",
            length: SuggestionLength(tokenLimit: 6),
            isOpen: true,
            latency: 0
        )
        XCTAssertFalse(session.isExhausted)
        XCTAssertTrue(session.advancing(by: 4).isExhausted)
    }

    /// A ghost that stops before a piece too long for the token limit is full, not waiting for more;
    /// one that stops before a word still being decoded is not.
    func test_activeSuggestionSession_knowsWhenTheNextPieceDoesNotFitTheLimit() {
        let cut = ActiveSuggestionSession(
            baseContext: CotabbyTestFixtures.focusedInputContext(),
            fullText: " Thanks! 2025",
            length: SuggestionLength(tokenLimit: 6),
            tokens: [unit(7), unit(1), unit(1), unit(1), unit(1), unit(1), unit(1)],
            isOpen: true,
            latency: 0
        )
        XCTAssertEqual(cut.remainingText, " Thanks")
        XCTAssertTrue(cut.isCutAtTokenLimit)

        let waiting = ActiveSuggestionSession(
            baseContext: CotabbyTestFixtures.focusedInputContext(),
            fullText: " see you tom",
            length: SuggestionLength(tokenLimit: 6),
            tokens: [unit(4), unit(4), unit(4)],
            isOpen: true,
            latency: 0
        )
        XCTAssertFalse(waiting.isCutAtTokenLimit)
    }

    /// A refill can turn a piece already shown into the start of a longer one: a final "." binds to
    /// the word after it once that word arrives. The ghost keeps what it showed instead of dropping
    /// the period, and taking or typing words never lowers that floor.
    func test_activeSuggestionSession_neverShowsLessThanItShowed() throws {
        let session = ActiveSuggestionSession(
            baseContext: CotabbyTestFixtures.focusedInputContext(),
            fullText: " you tomorrow.",
            length: SuggestionLength(tokenLimit: 3),
            tokens: [unit(4), unit(9), unit(1)],
            latency: 0
        )
        XCTAssertEqual(session.remainingText, " you tomorrow.")

        let refilled = try XCTUnwrap(session.extendingPrediction(
            to: " you tomorrow. I'll go", addedTokens: [unit(2), unit(3), unit(3)], isOpen: true
        ))
        XCTAssertEqual(refilled.remainingText, " you tomorrow.", "the period stays shown, though it now leads ' I'll'")
        XCTAssertEqual(refilled.advancing(by: 4).remainingText, " tomorrow.")
    }

    /// While the user types fast the ghost offers only its next word; typing through it offers the
    /// following one, and showing the whole window again keeps what was shown.
    func test_activeSuggestionSession_nextWordOnlyOffersOneWordAndKeepsWhatWasShown() {
        let session = ActiveSuggestionSession(
            baseContext: CotabbyTestFixtures.focusedInputContext(),
            fullText: " see you tomorrow",
            length: SuggestionLength(tokenLimit: 6),
            tokens: [unit(4), unit(4), unit(9)],
            latency: 0,
            showsNextWordOnly: true
        )
        XCTAssertEqual(session.remainingText, " see")
        XCTAssertEqual(session.advancing(by: 4).remainingText, " you")
        XCTAssertEqual(session.showingNextWordOnly(false).remainingText, " see you tomorrow")

        let shown = session.showingNextWordOnly(false)
        XCTAssertEqual(shown.showing(atLeast: shown.shownEnd).showingNextWordOnly(true).remainingText, " see you tomorrow",
                       "holding a ghost already on screen takes back none of it")
    }

    private func unit(_ characterCount: Int) -> SuggestionToken {
        SuggestionToken(characterCount: characterCount)
    }
}
