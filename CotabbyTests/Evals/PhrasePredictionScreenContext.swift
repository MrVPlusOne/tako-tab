import Foundation
@testable import Cotabby

/// Bridges synthetic screen fixtures to the production OCR-to-request boundary. Owned by no
/// service and holding no state, this adapter is used by the live replay and model-free tests.
/// It deliberately stops short of capture/Vision: text quality is controlled so changes in
/// context use can be measured independently from recognition quality or window permissions.
@MainActor
enum PhrasePredictionScreenContext {
    static func request(
        checkpoint: PhrasePredictionScorer.Checkpoint,
        scenario: PhrasePredictionCorpus.ScreenScenario,
        condition: PhrasePredictionScorer.ContextCondition,
        settings: SuggestionSettingsSnapshot,
        configuration: SuggestionConfiguration,
        promptVariant: String = "production",
        history: (any SuggestionHistoryProviding)? = nil,
        contextScale: Double = 1
    ) -> SuggestionRequest {
        let context = CotabbyTestFixtures.focusedInputContext(
            applicationName: scenario.applicationName, bundleIdentifier: scenario.bundleIdentifier,
            precedingText: checkpoint.prefix, trailingText: scenario.documentSuffix ?? "",
            windowTitle: scenario.windowTitle, fieldPlaceholder: scenario.fieldPlaceholder
        )
        let excerpt: String?
        if condition == .screen {
            // Fixed geometry models document/thread content above a composer. Include only the
            // already-typed draft as an OCR echo; the production selector must remove it. The
            // complete reference sentence is never available at this boundary.
            // Each line gets its own height, top down from 0.95 to 0.3, so the selector's nearest-first
            // ranking follows the text's order: a corpus screen re-read from a real capture is already
            // in prompt order, nearest the field last. A floor shared by every line past the twelfth
            // once made long screens keep lines near their top and drop the ones next to the field.
            let sourceLines = scenario.screenText.components(separatedBy: .newlines)
            let step = 0.65 / Double(max(1, sourceLines.count - 1))
            var lines = sourceLines.enumerated().map { index, text in
                OCRTextHygiene.OCRLine(text: text, confidence: 0.99,
                    boundingBox: CGRect(x: 0.12, y: 0.95 - Double(index) * step, width: 0.78, height: 0.04))
            }
            lines += checkpoint.prefix.components(separatedBy: .newlines).map {
                OCRTextHygiene.OCRLine(text: $0, confidence: 0.99,
                    boundingBox: CGRect(x: 0.12, y: 0.12, width: 0.78, height: 0.04))
            }
            let visual = VisualContextConfiguration.forEngine(.llamaOpenSource)
            excerpt = VisualContextExcerptSelector.select(
                lines: lines, fieldText: checkpoint.prefix,
                focusBounds: CGRect(x: 0.12, y: 0.05, width: 0.78, height: 0.15),
                maxCharacters: Int(Double(visual.maxSummaryCharacters) * contextScale)
            )
        } else {
            excerpt = nil
        }
        // Both conditions use identical field history and surface metadata. Only the visible
        // OCR excerpt differs; the factory still applies its prompt budgets.
        let request = SuggestionRequestFactory.buildRequest(
            context: context, settings: settings, configuration: configuration,
            visualContextSummary: excerpt,
            historyExamples: history?.historyExamples(for: context, engine: settings.selectedEngine) ?? [],
            // The app's opt-in infill prompt, as the factory builds it when the model can read it.
            usesFillInTheMiddle: promptVariant == "fill-in-the-middle"
        ).request
        if contextScale > 1 {
            return scaled(request, context: context, excerpt: excerpt, scale: contextScale, configuration: configuration)
        }
        guard ["compact-surface", "compact-language"].contains(promptVariant) else { return request }
        // Keep rejected prompt experiments opt-in and outside app settings. Production uses
        // the factory unchanged; comparisons replace only the prompt representation.
        let languages = LanguageCatalog.normalize(settings.responseLanguages)
        let compactLanguage = languages.isEmpty ? nil : "Usual language: " + languages.joined(separator: ", ") + "."
        let prompt = BaseCompletionPromptRenderer.prompt(
            prefixText: request.prefixText, userName: request.userName, trailingText: context.trailingText,
            maxSuffixCharacters: request.maxSuffixCharacters,
            extendedContext: request.extendedContext,
            languageInstruction: promptVariant == "compact-language" ? compactLanguage : request.languageInstruction,
            visualContextSummary: request.visualContextSummary,
            surfaceContext: request.surfaceContext, historyExamples: request.historyExamples,
            usesCompactSurfaceContext: promptVariant == "compact-surface",
            tokenBudget: SuggestionRequestFactory.promptTokenBudget(
                configuredBudget: configuration.llamaPromptTokenBudget,
                maxPredictionTokens: request.maxPredictionTokens
            )
        )
        return SuggestionRequest(
            context: request.context, prefixText: request.prefixText, prompt: prompt,
            generation: request.generation, maxPredictionTokens: request.maxPredictionTokens,
            temperature: request.temperature, topK: request.topK, topP: request.topP,
            minP: request.minP, repetitionPenalty: request.repetitionPenalty, randomSeed: request.randomSeed,
            maxSuffixCharacters: request.maxSuffixCharacters,
            completionLengthInstruction: request.completionLengthInstruction, userName: request.userName, extendedContext: request.extendedContext,
            languageInstruction: request.languageInstruction,
            visualContextSummary: request.visualContextSummary, surfaceContext: request.surfaceContext,
            historyExamples: request.historyExamples,
            isMultiLineEnabled: request.isMultiLineEnabled, requestID: request.requestID
        )
    }

    /// The production request with every prompt length limit multiplied by `scale`: the screen
    /// excerpt's characters and its 1,200-token estimate, the prompt's character budget and screen
    /// section, and (through `configuration`) the token budget. The other request fields and the
    /// renderer are the product's, so only the amount of context differs.
    private static func scaled(
        _ request: SuggestionRequest, context: FocusedInputContext, excerpt: String?, scale: Double,
        configuration: SuggestionConfiguration
    ) -> SuggestionRequest {
        let screenCharacters = Int(Double(VisualContextConfiguration.local.maxSummaryCharacters) * scale)
        var summary = excerpt.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).suffix(screenCharacters)) }
        // Same estimate and non-ASCII surcharge as `SuggestionRequestFactory.activeVisualContextSummary`.
        let surcharge = { (text: String) in
            text.unicodeScalars.filter { !$0.isASCII && !SuggestionUnits.isSpaceless(Character($0)) }.count * 2
        }
        while let text = summary, TokenCountEstimator.estimate(text) + surcharge(text) > Int(1200 * scale) {
            summary = String(text.suffix(text.count * 9 / 10))
        }
        summary = summary?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let text = summary, !text.contains(where: { $0.isLetter || $0.isNumber }) { summary = nil }
        let prompt = BaseCompletionPromptRenderer.prompt(
            prefixText: request.prefixText, userName: request.userName, trailingText: context.trailingText,
            maxSuffixCharacters: request.maxSuffixCharacters, extendedContext: request.extendedContext,
            languageInstruction: request.languageInstruction, visualContextSummary: summary,
            surfaceContext: request.surfaceContext, historyExamples: request.historyExamples,
            contextBudget: Int(Double(BaseCompletionPromptRenderer.defaultContextBudget) * scale),
            maxScreenCharacters: screenCharacters,
            tokenBudget: SuggestionRequestFactory.promptTokenBudget(
                configuredBudget: configuration.llamaPromptTokenBudget, maxPredictionTokens: request.maxPredictionTokens
            )
        )
        return SuggestionRequest(
            context: request.context, prefixText: request.prefixText, prompt: prompt,
            generation: request.generation, maxPredictionTokens: request.maxPredictionTokens,
            temperature: request.temperature, topK: request.topK, topP: request.topP,
            minP: request.minP, repetitionPenalty: request.repetitionPenalty, randomSeed: request.randomSeed,
            maxSuffixCharacters: request.maxSuffixCharacters,
            completionLengthInstruction: request.completionLengthInstruction, userName: request.userName,
            extendedContext: request.extendedContext, languageInstruction: request.languageInstruction,
            visualContextSummary: summary, surfaceContext: request.surfaceContext,
            historyExamples: request.historyExamples,
            isMultiLineEnabled: request.isMultiLineEnabled, requestID: request.requestID
        )
    }
}
