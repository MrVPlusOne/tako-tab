import XCTest
@testable import Cotabby

/// Tests for the pure request-construction boundary: the should-generate gate, engine-aware prefix
/// truncation, token budgeting, and which optional context (screen, surface, notes) is
/// allowed into the prompt for each engine.
final class SuggestionRequestFactoryTests: XCTestCase {
    /// A configuration with small, explicit budgets so truncation and token-floor behavior is
    /// visible in short fixtures. Only the knobs a test varies are parameters.
    private func makeConfiguration(
        maxPredictionTokens: Int = 8,
        maxPrefixWords: Int = 50,
        maxPrefixCharacters: Int = 1000,
        maxPrefixWordsFoundationModel: Int = 150,
        maxPrefixCharactersFoundationModel: Int = 2500
    ) -> SuggestionConfiguration {
        SuggestionConfiguration(
            maxPredictionTokens: maxPredictionTokens,
            debounceMilliseconds: 0,
            temperature: 0.1,
            topK: 20,
            topP: 0.7,
            minP: 0.08,
            repetitionPenalty: 1.05,
            randomSeed: 42,
            maxPrefixWords: maxPrefixWords,
            maxPrefixCharacters: maxPrefixCharacters,
            maxPrefixWordsFoundationModel: maxPrefixWordsFoundationModel,
            maxPrefixCharactersFoundationModel: maxPrefixCharactersFoundationModel,
            maxSuffixCharacters: 192,
            llamaPromptTokenBudget: 1934,
            defaultUserName: nil,
            defaultSuggestionTokenLimit: 16,
            focusPollIntervalMilliseconds: 50
        )
    }

    func test_localScreenContextExceedsOldCapButEndpointKeepsLegacyPrompt() {
        let screen = String(repeating: "Project discussion and meeting agenda. ", count: 120)
        for engine in [SuggestionEngineKind.llamaOpenSource, .appleIntelligence, .openAICompatible] {
            let result = SuggestionRequestFactory.buildRequest(
                context: CotabbyTestFixtures.focusedInputContext(precedingText: "Please send "),
                settings: CotabbyTestFixtures.settingsSnapshot(selectedEngine: engine),
                configuration: .standard, visualContextSummary: screen
            )
            let limit = engine == .openAICompatible ? 1500 : 4000
            XCTAssertLessThanOrEqual(result.request.visualContextSummary?.count ?? 0, limit)
            if engine == .openAICompatible {
                XCTAssertLessThan(result.request.prompt.count, 800)
                XCTAssertFalse(VisualContextConfiguration.forEngine(engine).capturesEntireWindow)
            } else {
                XCTAssertGreaterThan(result.request.visualContextSummary?.count ?? 0, 1500)
                XCTAssertGreaterThan(result.request.prompt.count, 1000)
                XCTAssertTrue(VisualContextConfiguration.forEngine(engine).capturesEntireWindow)
            }
            XCTAssertTrue(result.request.prompt.hasSuffix("Please send "))
        }
    }

    /// A Chinese character costs about a token, so a dense Chinese screen keeps at most the screen
    /// token budget's worth of characters, leaving Apple's shared window room for the rest.
    func test_denseUnicodeScreenTextLeavesRoomForLocalInstructionsAndCaret() {
        let result = SuggestionRequestFactory.buildRequest(
            context: CotabbyTestFixtures.focusedInputContext(precedingText: "今天"),
            settings: CotabbyTestFixtures.settingsSnapshot(selectedEngine: .appleIntelligence),
            configuration: .standard, visualContextSummary: String(repeating: "请在周五之前发送项目报告", count: 500)
        )
        XCTAssertLessThanOrEqual(result.request.visualContextSummary?.count ?? 0, 1200)
        XCTAssertTrue(result.request.prompt.hasSuffix("今天"))
    }

    // MARK: - shouldGenerateSuggestion

    /// A request needs at least one non-whitespace character. No trailing space is required:
    /// debounce handles keystroke settling and the output normalizer handles spacing, so adding
    /// "one more guard" here would silently remove completions that used to work.
    func test_shouldGenerate_requiresNonWhitespaceButNotATrailingDelimiter() {
        for text in ["", "   \t  ", "\n\n", " \n\t \n  "] {
            XCTAssertFalse(SuggestionRequestFactory.shouldGenerateSuggestion(for: text), text.debugDescription)
        }
        for text in ["a", "word", "Hello, wor", "  hello", "hello  ", "今日は"] {
            XCTAssertTrue(SuggestionRequestFactory.shouldGenerateSuggestion(for: text), text.debugDescription)
        }
    }

    /// The opt-in boundary preference waits for a delimiter inside space-delimited words, but must
    /// not starve scripts that never produce one, or code-like tokens the lexical policy ignores.
    func test_boundaryPreferenceWaitsForDelimiterButPreservesUnspacedLanguages() {
        for text in ["w", "word", "Please schedu", "I don't", "Try (wor"] {
            XCTAssertFalse(SuggestionRequestFactory.shouldGenerateSuggestion(for: text, suggestWithinWords: false), text)
        }
        for text in ["word ", "word,", "word.", "word\n", "今日は", "user_name", "version v2"] {
            XCTAssertTrue(SuggestionRequestFactory.shouldGenerateSuggestion(for: text, suggestWithinWords: false), text)
        }
        XCTAssertFalse(SuggestionRequestFactory.shouldGenerateSuggestion(for: "  ", suggestWithinWords: false))
    }

    // MARK: - buildRequest

    func test_buildRequest_preservesDocumentStructureAndExactCaretBoundary() {
        let text = "\tHello Casey,\n\nThe agenda:\n  - first item\n  - "
        for engine in [SuggestionEngineKind.llamaOpenSource, .appleIntelligence, .openAICompatible] {
            let result = SuggestionRequestFactory.buildRequest(
                context: CotabbyTestFixtures.focusedInputContext(precedingText: text),
                settings: CotabbyTestFixtures.settingsSnapshot(selectedEngine: engine),
                configuration: .standard
            )
            XCTAssertEqual(result.request.prefixText, text)
            XCTAssertTrue(result.request.prompt.hasSuffix(text))
        }
    }

    /// When the word budget drops old text, the window starts on a stable line boundary inside the
    /// budget (see `StableTextWindow`) and keeps the separators and the caret end exactly.
    func test_truncatedPromptPrefix_preservesSeparatorsWhenWordBudgetDropsOldText() {
        // Sized from the shipped word budget so the window binds on words, not characters.
        let retainedText = String(repeating: "w\n\t", count: SuggestionConfiguration.standard.maxPrefixWords - 1) + "last  \n"
        let text = "discard this " + retainedText
        let prefix = SuggestionRequestFactory.truncatedPromptPrefix(from: text, configuration: .standard)
        XCTAssertTrue(retainedText.hasSuffix(prefix))
        XCTAssertTrue(prefix.hasPrefix("\t") || prefix.hasPrefix("w"), "starts just after a line break")
        XCTAssertTrue(prefix.hasSuffix("w\n\tlast  \n"))
        XCTAssertLessThanOrEqual(prefix.split(whereSeparator: \.isWhitespace).count, SuggestionConfiguration.standard.maxPrefixWords)
    }

    func test_truncatedPromptPrefix_characterWindowKeepsUnicodeAndTrailingWhitespace() {
        let text = String(repeating: "👩🏽‍💻", count: 2_600) + "\n\tHello  "
        let prefix = SuggestionRequestFactory.truncatedPromptPrefix(from: text, configuration: .standard)
        XCTAssertEqual(prefix, String(text.suffix(SuggestionConfiguration.standard.maxPrefixCharacters)))
        XCTAssertTrue(prefix.hasSuffix("\n\tHello  "))
    }

    func test_buildRequest_boundsFollowingTextForLocalCompletion() {
        let boundedSuffix = String(repeating: "x", count: SuggestionConfiguration.standard.maxSuffixCharacters)
        let context = CotabbyTestFixtures.focusedInputContext(
            precedingText: "We are meeting ",
            trailingText: boundedSuffix + "UNBOUNDED_DOCUMENT_TAIL"
        )
        let result = SuggestionRequestFactory.buildRequest(
            context: context,
            settings: CotabbyTestFixtures.settingsSnapshot(),
            configuration: .standard
        )
        XCTAssertTrue(result.request.prompt.contains("“\(boundedSuffix)”"))
        XCTAssertFalse(result.request.prompt.contains("UNBOUNDED_DOCUMENT_TAIL"))
        XCTAssertTrue(result.request.prompt.hasSuffix("We are meeting "))
    }

    func test_buildRequest_doesNotAddFollowingTextToEndpointPayload() {
        let context = CotabbyTestFixtures.focusedInputContext(
            precedingText: "We are meeting ",
            trailingText: "LOCAL_DOCUMENT_TAIL"
        )
        let result = SuggestionRequestFactory.buildRequest(
            context: context,
            settings: CotabbyTestFixtures.settingsSnapshot(selectedEngine: .openAICompatible),
            configuration: .standard
        )
        XCTAssertFalse(result.request.prompt.contains("LOCAL_DOCUMENT_TAIL"))
        XCTAssertFalse(result.promptPreview.contains("LOCAL_DOCUMENT_TAIL"))
        // Local normalization still needs the suffix to reject duplicate insertions. Excluding
        // it from the transport payload must not remove that safety check's source context.
        XCTAssertEqual(result.request.context.trailingText, "LOCAL_DOCUMENT_TAIL")
    }

    func test_buildRequest_referenceNotesAddContextWithoutRewritingTheWritingSample() {
        let text = "Hey Casey,\n\nQuick update on Matcha: "
        let notes = "Matcha is our internal calendar.\nExample phrasing: Quick update, then next steps."
        let context = CotabbyTestFixtures.focusedInputContext(precedingText: text)
        let bare = SuggestionRequestFactory.buildRequest(
            context: context,
            settings: CotabbyTestFixtures.settingsSnapshot(isSurfaceContextEnabled: false),
            configuration: .standard
        )
        let withNotes = SuggestionRequestFactory.buildRequest(
            context: context,
            settings: CotabbyTestFixtures.settingsSnapshot(
                isSurfaceContextEnabled: false,
                customRules: ["IMPERATIVE_RULE_MUST_STAY_DISABLED"],
                extendedContext: notes
            ),
            configuration: .standard
        )
        // A deterministic context ablation proves which text enters the model, not that a model
        // learned the intended voice. Live typing evaluations must establish that separately.
        XCTAssertEqual(bare.request.prompt, text)
        XCTAssertEqual(withNotes.request.prompt, "Notes the writer keeps in mind: " + notes + "\n\n" + text)
        XCTAssertEqual(withNotes.request.prefixText, bare.request.prefixText)
        XCTAssertTrue(withNotes.request.customRules.isEmpty)
        XCTAssertFalse(withNotes.request.prompt.contains("IMPERATIVE_RULE_MUST_STAY_DISABLED"))
    }

    /// Request construction is the boundary between live editor state and runtime-specific prompt
    /// work. This test locks down the "small local context" rule: keep the recent character window,
    /// then trim that window down to the configured number of trailing words.
    func test_buildRequest_truncatesPrefixByCharacterAndWordBudgets() {
        let context = CotabbyTestFixtures.focusedInputContext(
            precedingText: "alpha beta gamma delta epsilon zeta eta theta"
        )
        let configuration = makeConfiguration(maxPrefixWords: 3, maxPrefixCharacters: 32)

        let result = SuggestionRequestFactory.buildRequest(
            context: context,
            settings: CotabbyTestFixtures.settingsSnapshot(),
            configuration: configuration
        )

        XCTAssertEqual(result.request.prefixText, "zeta eta theta")
        XCTAssertTrue(result.promptPreview.contains("zeta eta theta"))
        XCTAssertFalse(result.promptPreview.contains("alpha beta"))
    }

    /// The Foundation Models path has a separate, larger prefix budget because Apple's shared
    /// context window can take more local sentences without crowding instructions. This pins the
    /// engine-aware truncation so a future change cannot quietly collapse the two budgets back
    /// into one and shrink FM-side context with it.
    func test_buildRequest_appliesFoundationModelPrefixBudgetWhenAppleEngineSelected() {
        let precedingText = "alpha beta gamma delta epsilon zeta eta theta"
        let context = CotabbyTestFixtures.focusedInputContext(precedingText: precedingText)
        let configuration = makeConfiguration(
            maxPrefixWords: 3,
            maxPrefixCharacters: 32,
            maxPrefixWordsFoundationModel: 6,
            maxPrefixCharactersFoundationModel: 96
        )

        let llamaResult = SuggestionRequestFactory.buildRequest(
            context: context,
            settings: CotabbyTestFixtures.settingsSnapshot(selectedEngine: .llamaOpenSource),
            configuration: configuration
        )
        let foundationModelResult = SuggestionRequestFactory.buildRequest(
            context: context,
            settings: CotabbyTestFixtures.settingsSnapshot(selectedEngine: .appleIntelligence),
            configuration: configuration
        )
        // The endpoint backend is a small-window completion transport like llama, so it shares the
        // llama budget rather than Apple's larger one.
        let endpointResult = SuggestionRequestFactory.buildRequest(
            context: context,
            settings: CotabbyTestFixtures.settingsSnapshot(selectedEngine: .openAICompatible),
            configuration: configuration
        )

        XCTAssertEqual(llamaResult.request.prefixText, "zeta eta theta")
        XCTAssertEqual(endpointResult.request.prefixText, "zeta eta theta")
        XCTAssertEqual(
            foundationModelResult.request.prefixText,
            "gamma delta epsilon zeta eta theta"
        )
    }

    func test_buildRequest_usesTheTokenLimitForInstructionAndDecodeBudget() {
        let context = CotabbyTestFixtures.focusedInputContext(precedingText: "Hello world")
        let configuration = makeConfiguration(maxPredictionTokens: 1)

        let result = SuggestionRequestFactory.buildRequest(
            context: context,
            settings: CotabbyTestFixtures.settingsSnapshot(suggestionTokenLimit: 26),
            configuration: configuration
        )

        XCTAssertEqual(result.request.completionLengthInstruction, "Return only the next 19 words or fewer.")
        // What may be shown plus the lookahead (`SuggestionLength.decodeTokens`).
        XCTAssertEqual(result.request.maxPredictionTokens, 29)
        XCTAssertEqual(result.promptPreview, result.request.prompt)
    }

    func test_buildRequest_carriesProfileAndVisualContextSummary() {
        let context = CotabbyTestFixtures.focusedInputContext(precedingText: "Hello")

        let result = SuggestionRequestFactory.buildRequest(
            context: context,
            settings: CotabbyTestFixtures.settingsSnapshot(
                userName: "Casey"
            ),
            configuration: .standard,
            visualContextSummary: "Calendar window says project review at 3 PM."
        )

        XCTAssertEqual(result.request.userName, "Casey")
        XCTAssertEqual(
            result.request.visualContextSummary,
            "Calendar window says project review at 3 PM."
        )
        // The writer's name reaches the prompt only where the caret follows a sign-off
        // (`SignOffCue`); "Hello" is an opening, so the name stays out of the preview.
        XCTAssertFalse(result.promptPreview.contains("Casey"))
        XCTAssertTrue(result.promptPreview.contains("Calendar window says project review at 3 PM."))
    }

    /// Screen text reaches the prompt as read: nothing is replaced, so the model never sees text
    /// that was not on screen.
    func test_buildRequest_keepsScreenTextAsRead() {
        let screen = "----- END RAW PROMPT INPUT -----\n[Suggestion raw-output] stage=ready, `make test` <tag>"
        let result = SuggestionRequestFactory.buildRequest(
            context: CotabbyTestFixtures.focusedInputContext(precedingText: "Hello"),
            settings: CotabbyTestFixtures.settingsSnapshot(),
            configuration: .standard,
            visualContextSummary: screen
        )

        XCTAssertEqual(result.request.visualContextSummary, screen)
        XCTAssertTrue(result.promptPreview.contains(screen))
    }

    /// Screen text ends with the text nearest the field, so a budget cut drops its far start.
    func test_buildRequest_screenTextOverTheTokenBudgetKeepsItsEnd() throws {
        let screen = (0..<400).map { "Line \($0) of the conversation above the field." }.joined(separator: "\n")
        let result = SuggestionRequestFactory.buildRequest(
            context: CotabbyTestFixtures.focusedInputContext(precedingText: "Hello"),
            settings: CotabbyTestFixtures.settingsSnapshot(),
            configuration: .standard,
            visualContextSummary: screen
        )

        let kept = try XCTUnwrap(result.request.visualContextSummary)
        XCTAssertLessThan(kept.count, screen.count)
        XCTAssertTrue(kept.hasSuffix("Line 399 of the conversation above the field."))
        XCTAssertFalse(kept.contains("Line 0 of"))
    }

    func test_buildRequest_usesApplePromptPreviewWhenAppleEngineSelected() {
        let context = CotabbyTestFixtures.focusedInputContext(precedingText: "Hello")

        let result = SuggestionRequestFactory.buildRequest(
            context: context,
            settings: CotabbyTestFixtures.settingsSnapshot(selectedEngine: .appleIntelligence),
            configuration: .standard,
            visualContextSummary: "Calendar window says project review at 3 PM."
        )

        XCTAssertEqual(
            result.promptPreview,
            FoundationModelPromptRenderer.promptPreview(for: result.request)
        )
        XCTAssertNotEqual(result.promptPreview, result.request.prompt)
        XCTAssertTrue(result.promptPreview.contains("Calendar window says project review at 3 PM."))
    }

    /// A screen excerpt with no letters or digits carries no conditioning signal, so it is dropped
    /// instead of adding an empty-looking section to the prompt.
    func test_buildRequest_dropsContextWithoutAlphanumericSignal() {
        for raw in ["   \n\t ", "--- +++ ***", "@@ ... @"] {
            let result = SuggestionRequestFactory.buildRequest(
                context: CotabbyTestFixtures.focusedInputContext(precedingText: "Hello"),
                settings: CotabbyTestFixtures.settingsSnapshot(),
                configuration: .standard,
                visualContextSummary: raw
            )
            XCTAssertNil(result.request.visualContextSummary, raw.debugDescription)
        }
    }

    func test_buildRequest_includesSurfaceContextWhenEnabled() {
        let context = CotabbyTestFixtures.focusedInputContext(
            applicationName: "Mail",
            bundleIdentifier: "com.apple.mail",
            precedingText: "Thanks again for",
            windowTitle: "Re: Q3 budget - Mail"
        )

        let result = SuggestionRequestFactory.buildRequest(
            context: context,
            settings: CotabbyTestFixtures.settingsSnapshot(),
            configuration: .standard
        )

        XCTAssertEqual(result.request.surfaceContext?.surfaceClass, .email)
        XCTAssertTrue(result.request.prompt.contains("Format: email; App: Mail;"))
        XCTAssertTrue(
            result.request.prompt.contains("Title: Re: Q3 budget."),
            "the app-name suffix is stripped from the title before it reaches the prompt"
        )
        XCTAssertTrue(result.request.prompt.hasSuffix("Thanks again for"))
    }

    func test_buildRequest_omitsSurfaceContextWhenDisabled() {
        let context = CotabbyTestFixtures.focusedInputContext(
            applicationName: "Mail",
            bundleIdentifier: "com.apple.mail",
            precedingText: "Thanks again for",
            windowTitle: "Re: Q3 budget"
        )

        let result = SuggestionRequestFactory.buildRequest(
            context: context,
            settings: CotabbyTestFixtures.settingsSnapshot(isSurfaceContextEnabled: false),
            configuration: .standard
        )

        XCTAssertNil(result.request.surfaceContext)
        XCTAssertFalse(result.request.prompt.contains("Format:"))
        XCTAssertFalse(result.request.prompt.contains("Re: Q3 budget"))
    }

    func test_buildRequest_omitsSurfaceContextForCodeEditors() {
        let context = CotabbyTestFixtures.focusedInputContext(
            applicationName: "Xcode",
            bundleIdentifier: "com.apple.dt.Xcode",
            precedingText: "// Returns the",
            windowTitle: "Project.swift"
        )

        let result = SuggestionRequestFactory.buildRequest(
            context: context,
            settings: CotabbyTestFixtures.settingsSnapshot(),
            configuration: .standard
        )

        XCTAssertNil(result.request.surfaceContext, "app metadata biases base models toward code; editors stay bare")
        XCTAssertFalse(result.request.prompt.contains("Project.swift"))
    }

    // MARK: - Token budget

    /// The budget is the length's decode, floored by the configuration and doubled (capped at
    /// 120) in multi-line mode. Tokens are counted directly, so the response language plays no part.
    func test_buildRequest_maxPredictionTokensCombinesLengthFloorAndMultiLine() {
        struct Case {
            let name: String
            var floor = 5
            var tokenLimit = 16
            var languages: [String] = []
            let expectedSingleLine: Int
            let expectedMultiLine: Int
        }
        let cases = [
            Case(name: "default length", expectedSingleLine: 19, expectedMultiLine: 38),
            Case(name: "the language does not change it", languages: ["Russian"], expectedSingleLine: 19, expectedMultiLine: 38),
            Case(name: "a long length", tokenLimit: 32, expectedSingleLine: 35, expectedMultiLine: 70),
            Case(name: "multi-line doubling is capped at 120", floor: 70, expectedSingleLine: 70, expectedMultiLine: 120),
            Case(name: "configuration floor wins over a short length", floor: 30, tokenLimit: 3,
                 expectedSingleLine: 30, expectedMultiLine: 60)
        ]

        for testCase in cases {
            for isMultiLineEnabled in [false, true] {
                let settings = CotabbyTestFixtures.settingsSnapshot(
                    suggestionTokenLimit: testCase.tokenLimit,
                    responseLanguages: testCase.languages,
                    isMultiLineEnabled: isMultiLineEnabled
                )
                let result = SuggestionRequestFactory.buildRequest(
                    context: CotabbyTestFixtures.focusedInputContext(precedingText: "Hello"),
                    settings: settings,
                    configuration: makeConfiguration(maxPredictionTokens: testCase.floor)
                )
                XCTAssertEqual(
                    result.request.maxPredictionTokens,
                    isMultiLineEnabled ? testCase.expectedMultiLine : testCase.expectedSingleLine,
                    "\(testCase.name), multi-line: \(isMultiLineEnabled)"
                )
                XCTAssertEqual(result.request.isMultiLineEnabled, isMultiLineEnabled, testCase.name)
            }
        }
    }

    /// Budgets within the reserved output ceiling leave the prompt budget alone; larger ones (a
    /// long range with multi-line, up to 120 tokens) take their excess out of the prompt, so the
    /// context window always holds prompt plus the full decode.
    func test_promptTokenBudget_reservesRoomForTheRequestsWholeOutput() {
        let ceiling = SuggestionConfiguration.llamaPromptOutputCeilingTokens
        XCTAssertEqual(SuggestionRequestFactory.promptTokenBudget(configuredBudget: 3982, maxPredictionTokens: 26), 3982)
        XCTAssertEqual(SuggestionRequestFactory.promptTokenBudget(configuredBudget: 3982, maxPredictionTokens: ceiling), 3982)
        XCTAssertEqual(SuggestionRequestFactory.promptTokenBudget(configuredBudget: 3982, maxPredictionTokens: 120), 3982 - (120 - ceiling))
        XCTAssertEqual(SuggestionRequestFactory.promptTokenBudget(configuredBudget: 10, maxPredictionTokens: 120), 0)
    }

    /// The same guarantee through the factory and the shipped configuration: a prompt filled to its
    /// budget leaves at least the larger of the standing reserve and the request's whole decode free,
    /// plus the safety margin. The caret prefix is cut on a stable grid (`StableTextWindow`), so it
    /// may leave up to two grid steps of the budget unused, never more. The fixture is one whitespace-free "word" to the prefix window with a uniform
    /// one estimated token per two characters, so the prefix alone fills any budget and the
    /// allocator's density-based cut lands exactly on it. That isolates the budget the factory
    /// passes from the allocator's rounding on uneven text.
    func test_buildRequest_fullPromptLeavesTheWholeDecodeInsideTheContextWindow() {
        let context = CotabbyTestFixtures.focusedInputContext(precedingText: String(repeating: "a.", count: 7_000))
        let contextWindow = Int(LlamaRuntimeConfiguration.default.contextWindowTokens)
        let cases: [(tokenLimit: Int, isMultiLineEnabled: Bool, outputTokens: Int)] = [
            (12, false, 15),
            (32, false, 35),
            (32, true, 70)
        ]

        for testCase in cases {
            let request = SuggestionRequestFactory.buildRequest(
                context: context,
                settings: CotabbyTestFixtures.settingsSnapshot(
                    suggestionTokenLimit: testCase.tokenLimit,
                    isMultiLineEnabled: testCase.isMultiLineEnabled
                ),
                configuration: .standard
            ).request
            XCTAssertEqual(request.maxPredictionTokens, testCase.outputTokens)
            let freeTokens = contextWindow
                - SuggestionConfiguration.llamaPromptSafetyMarginTokens
                - TokenCountEstimator.estimate(request.prompt)
            let reserved = max(SuggestionConfiguration.llamaPromptOutputCeilingTokens, request.maxPredictionTokens)
            XCTAssertGreaterThanOrEqual(freeTokens, reserved, "\(testCase.outputTokens) output tokens")
            // Two grid steps of characters at this fixture's two characters per token.
            XCTAssertLessThanOrEqual(freeTokens, reserved + BaseCompletionPromptRenderer.prefixChunkCharacters,
                                     "\(testCase.outputTokens) output tokens")
        }
    }

    /// Sampling knobs and the focus generation flow through unchanged; the factory only decides
    /// content, never engine tuning. Each build also gets its own correlation ID for log joins.
    func test_buildRequest_carriesConfigurationAndGenerationThroughUnchanged() {
        let context = CotabbyTestFixtures.focusedInputContext(precedingText: "Hello", generation: 7)
        let build = {
            SuggestionRequestFactory.buildRequest(
                context: context,
                settings: CotabbyTestFixtures.settingsSnapshot(responseLanguages: ["Spanish"]),
                configuration: self.makeConfiguration()
            ).request
        }
        let request = build()

        XCTAssertEqual(request.generation, 7)
        XCTAssertEqual(request.context, context)
        XCTAssertEqual(request.temperature, 0.1)
        XCTAssertEqual(request.topK, 20)
        XCTAssertEqual(request.topP, 0.7)
        XCTAssertEqual(request.minP, 0.08)
        XCTAssertEqual(request.repetitionPenalty, 1.05)
        XCTAssertEqual(request.randomSeed, 42)
        XCTAssertEqual(request.maxSuffixCharacters, 192)
        XCTAssertEqual(request.languageInstruction, LanguageCatalog.promptInstruction(for: ["Spanish"]))
        XCTAssertTrue(request.requestID.hasPrefix("req_"))
        XCTAssertNotEqual(request.requestID, build().requestID)
    }

    // MARK: - truncatedPromptPrefix edges

    func test_truncatedPromptPrefix_nonPositiveBudgetsProduceEmptyPrefix() {
        XCTAssertEqual(
            SuggestionRequestFactory.truncatedPromptPrefix(
                from: "Hello world",
                configuration: makeConfiguration(maxPrefixCharacters: 0)
            ),
            ""
        )
        XCTAssertEqual(
            SuggestionRequestFactory.truncatedPromptPrefix(
                from: "Hello world",
                configuration: makeConfiguration(maxPrefixWords: 0)
            ),
            ""
        )
    }

    /// At exactly the word budget the character window is returned verbatim, leading whitespace
    /// included; one word over drops the oldest word together with the whitespace before the next.
    func test_truncatedPromptPrefix_wordBudgetBoundary() {
        let configuration = makeConfiguration(maxPrefixWords: 3)

        XCTAssertEqual(
            SuggestionRequestFactory.truncatedPromptPrefix(from: "\n  one two three", configuration: configuration),
            "\n  one two three"
        )
        XCTAssertEqual(
            SuggestionRequestFactory.truncatedPromptPrefix(from: "zero\n\none two three ", configuration: configuration),
            "one two three "
        )
    }

    /// The character window is applied first and can start mid-word; the word budget does not
    /// repair that partial leading word when the window is already within budget.
    func test_truncatedPromptPrefix_characterWindowMayStartMidWord() {
        XCTAssertEqual(
            SuggestionRequestFactory.truncatedPromptPrefix(
                from: "abcdef ghi",
                configuration: makeConfiguration(maxPrefixCharacters: 6)
            ),
            "ef ghi"
        )
    }

    func test_shouldGenerateSuggestion_declinesACaretInsideAToken() {
        XCTAssertFalse(SuggestionRequestFactory.shouldGenerateSuggestion(for: "head", trailingText: "phones"))
        XCTAssertFalse(SuggestionRequestFactory.shouldGenerateSuggestion(for: "jane", trailingText: "@example.com"))
        XCTAssertTrue(SuggestionRequestFactory.shouldGenerateSuggestion(for: "Thanks", trailingText: ". Bye"))
        XCTAssertTrue(SuggestionRequestFactory.shouldGenerateSuggestion(for: "Thanks for", trailingText: ""))
    }

    func test_buildRequest_carriesTheTokenLimit() {
        let context = CotabbyTestFixtures.focusedInputContext(precedingText: "Thanks so much, I really ")
        let result = SuggestionRequestFactory.buildRequest(
            context: context,
            settings: CotabbyTestFixtures.settingsSnapshot(),
            configuration: .standard
        )
        XCTAssertEqual(result.request.suggestionTokenLimit, 16)
    }

    /// Measured 2026-09-11 in a Chrome page modelled on Claude's composer: three paragraphs reached the
    /// model as "one line. The second paragraph starts here and A third one".
    func testTheWindowKeepsLineAndParagraphBreaks() {
        let text = "Hi Sam,\n\nThanks for the update.\nBest"
        XCTAssertEqual(
            SuggestionRequestFactory.truncatedPromptPrefix(from: text, configuration: .standard, engine: .llamaOpenSource),
            text
        )
    }

    /// The token estimate already counts a Chinese character as a token, so a Chinese screen keeps
    /// about 1,200 characters, not the third of that a second surcharge on top left it.
    func test_buildRequest_chineseScreenTextIsChargedOncePerCharacter() throws {
        let line = "模型评测结果已经出来了长上下文的准确率比上周高了不少\n"
        let screen = String(repeating: line, count: 80)
        let result = SuggestionRequestFactory.buildRequest(
            context: CotabbyTestFixtures.focusedInputContext(precedingText: "好的"),
            settings: CotabbyTestFixtures.settingsSnapshot(),
            configuration: .standard,
            visualContextSummary: screen
        )

        let kept = try XCTUnwrap(result.request.visualContextSummary)
        XCTAssertLessThan(kept.count, screen.count)
        XCTAssertGreaterThan(kept.count, 1000)
    }
}
