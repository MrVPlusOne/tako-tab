import XCTest
@testable import Cotabby

/// Tests for the length vocabulary in `SuggestionConfiguration.swift`: the token limit's clamping,
/// decode budget and prompt cue, the retired presets' carry-over, and the derived llama prompt
/// budget that must stay in lockstep with the runtime context window.
final class SuggestionConfigurationTests: XCTestCase {
    // MARK: - SuggestionLength

    func test_suggestionLength_clampsTheTokenLimit() {
        XCTAssertEqual(SuggestionLength(tokenLimit: 0).tokenLimit, 1)
        XCTAssertEqual(SuggestionLength(tokenLimit: 999).tokenLimit, SuggestionLength.tokenLimits.upperBound)
    }

    /// One generation decodes what may be shown plus a small lookahead, enough to finish a cut-off
    /// word and have about one more ready for a Tab; refills decode more once words are accepted.
    func test_suggestionLength_decodesASmallLookaheadPastWhatItShows() {
        XCTAssertEqual(SuggestionLength(tokenLimit: 1).decodeTokens, 4)
        XCTAssertEqual(SuggestionLength(tokenLimit: 6).decodeTokens, 9)
        XCTAssertEqual(SuggestionLength(tokenLimit: 32).decodeTokens, 35)
    }

    func test_suggestionLength_promptInstructionAndLabel() {
        XCTAssertEqual(SuggestionLength(tokenLimit: 1).promptInstruction, "Return only the next word.")
        XCTAssertEqual(SuggestionLength(tokenLimit: 8).promptInstruction, "Return only the next 6 words or fewer.")
        XCTAssertEqual(SuggestionLength(tokenLimit: 8).compactLabel, "8 tok")
    }

    // MARK: - SuggestionConfiguration

    func test_derivedLlamaPromptTokenBudget_subtractsOutputCeilingAndSafetyMarginFromContextWindow() {
        let expected = Int(LlamaRuntimeConfiguration.default.contextWindowTokens)
            - SuggestionConfiguration.llamaPromptOutputCeilingTokens
            - SuggestionConfiguration.llamaPromptSafetyMarginTokens

        XCTAssertEqual(SuggestionConfiguration.derivedLlamaPromptTokenBudget, expected)
        // The shipped configuration must use the derived value, not a stale literal.
        XCTAssertEqual(SuggestionConfiguration.standard.llamaPromptTokenBudget, expected)
    }
}
