import Foundation
@testable import Cotabby

/// A llama runtime that "predicts" a known document, so the ghost scenario
/// (`GhostTypingScenario`) runs through the real engine, normalizer, streaming, refills and
/// coordinator in the ordinary test suite, without a model and the same way every run.
///
/// It reads where the caret is from the prompt's last characters (the caret prefix is always the
/// prompt's end) and continues the document from there, token by token, with a short delay per
/// token and a cumulative partial after each, as the real decode loop does. A generation that runs
/// to its budget is open and can be continued (`continueGeneration`), and the document's end is
/// the model's end of text. At some carets, chosen by a hash of the caret's position and `seed`,
/// it predicts a different part of the document instead, so the scenario also meets wrong
/// suggestions and types its own words.
///
/// Tokens are shaped like a real tokenizer's: a leading space joins the word after it, long words
/// split into pieces of four, punctuation and line breaks are tokens of their own, and Chinese and
/// Japanese are one character per token (Qwen's way), or one dictionary word per token
/// (`wordTokens`, Gemma's way: 模型 / 然后 / 上传).
@MainActor
final class ScriptedLlamaRuntime: LlamaRuntimeGenerating {
    private let document: String
    private let seed: UInt64
    /// One caret in `wrongEvery` (on average) gets a wrong prediction; 0 never.
    private let wrongEvery: UInt64
    private let firstTokenNanoseconds: UInt64
    private let tokenNanoseconds: UInt64
    private let wordTokens: Bool
    /// Where each open generation stopped in `document` and the text it produced, by its id.
    private var openGenerations: [UUID: (end: String.Index, text: String)] = [:]
    /// One line per generation and refill, for a failing test's message.
    private(set) var log: [String] = []

    init(
        document: String, seed: UInt64 = 1, wrongEvery: UInt64 = 7,
        firstTokenMilliseconds: UInt64 = 20, tokenMilliseconds: UInt64 = 6, wordTokens: Bool = false
    ) {
        self.wordTokens = wordTokens
        self.document = document
        self.seed = seed
        self.wrongEvery = wrongEvery
        firstTokenNanoseconds = firstTokenMilliseconds * 1_000_000
        tokenNanoseconds = tokenMilliseconds * 1_000_000
    }

    func generate(
        prompt: String,
        options: LlamaGenerationOptions,
        onPartialRawText: (@Sendable (String, [GenerationTrace.Token]) -> Void)?
    ) async throws -> LlamaGenerationOutput {
        let start = prediction(after: prompt)
        let output: LlamaGenerationOutput
        do {
            try await sleep(firstTokenNanoseconds)
            output = try await decode(from: start, previous: "", options: options, onPartialRawText: onPartialRawText)
        } catch {
            log.append("generate …\(prompt.suffix(12).debugDescription) cancelled")
            throw error
        }
        log.append("generate …\(prompt.suffix(12).debugDescription) -> \(output.text.debugDescription)\(output.reachedTokenLimit ? " open" : "")")
        return output
    }

    func continueGeneration(_ continuation: GenerationContinuation, options: LlamaGenerationOptions) async throws
        -> LlamaGenerationOutput? {
        // Like the real runtime, any recorded decode can be continued again (it reads its tokens again).
        guard let open = openGenerations[continuation.id] else { return nil }
        var output = try await decode(from: open.end, previous: open.text, options: options, onPartialRawText: nil)
        output.resumedInPlace = true
        log.append("refill \(open.text.debugDescription) -> \(output.text.debugDescription)\(output.reachedTokenLimit ? " open" : "")")
        return output
    }

    func resetPromptCache() {}

    func prefill(prompt: String, options: LlamaGenerationOptions) async throws {}

    // MARK: - Prediction

    /// Where in `document` the text after the prompt's caret prefix is read from: right after the
    /// prompt's last characters, or, at a caret chosen to be wrong, the start of a later word.
    private func prediction(after prompt: String) -> String.Index {
        // The longest prompt tail found in the document (up to 48 characters) places the caret.
        var caret = document.endIndex
        for length in stride(from: min(48, prompt.count), through: 1, by: -1) {
            if let range = document.range(of: String(prompt.suffix(length)), options: .backwards) {
                caret = range.upperBound
                break
            }
        }
        let offset = UInt64(document.distance(from: document.startIndex, to: caret))
        guard wrongEvery > 0, Self.mix(offset &+ seed &* 0x9E37_79B9) % wrongEvery == 0 else { return caret }
        // A fluent but wrong continuation: the document from a later space or Chinese character.
        let starts = document.indices.filter { $0 > caret && (document[$0] == " " || GhostTypingScript.isSpaceless(document[$0])) }
        guard !starts.isEmpty else { return caret }
        return starts[Int(Self.mix(offset ^ seed) % UInt64(starts.count))]
    }

    private func decode(
        from start: String.Index, previous: String, options: LlamaGenerationOptions,
        onPartialRawText: (@Sendable (String, [GenerationTrace.Token]) -> Void)?
    ) async throws -> LlamaGenerationOutput {
        var text = previous
        var tokens: [GenerationTrace.Token] = []
        var cursor = start
        var reachedLimit = false
        while true {
            guard tokens.count < options.maxPredictionTokens else {
                reachedLimit = true
                break
            }
            guard let piece = Self.nextToken(in: document, from: cursor, wordTokens: wordTokens),
                  !(options.singleLine && piece.contains("\n")) else { break }
            try await sleep(tokenNanoseconds)
            cursor = document.index(cursor, offsetBy: piece.count)
            text += piece
            tokens.append(GenerationTrace.Token(text: piece, probability: 1))
            onPartialRawText?(text, tokens)
        }
        var output = LlamaGenerationOutput(text: text, averageLogprob: nil, suppressedByLowConfidence: false)
        output.tokens = tokens
        output.reachedTokenLimit = reachedLimit
        if reachedLimit {
            let id = UUID()
            openGenerations[id] = (cursor, text)
            output.continuation = GenerationContinuation(id: id, promptTokens: [], outputTokens: [], outputBytes: Array(text.utf8))
        }
        return output
    }

    /// The token at `index`, or nil at the document's end.
    static func nextToken(in text: String, from index: String.Index, wordTokens: Bool = false) -> String? {
        guard index < text.endIndex else { return nil }
        let first = text[index]
        if wordTokens, GhostTypingScript.isSpaceless(first) {
            let run = text[index...].prefix(while: GhostTypingScript.isSpaceless)
            var end = text.index(after: index)
            run.enumerateSubstrings(in: run.startIndex..<run.endIndex, options: .byWords) { _, range, _, stop in
                end = range.upperBound
                stop = true
            }
            return String(text[index..<end])
        }
        if GhostTypingScript.isSpaceless(first) || first.isNewline || (!first.isLetter && !first.isNumber && first != " ") {
            return String(first)
        }
        // A word, with the space that leads it, in pieces of at most four letters after the first.
        var end = text.index(after: index)
        var letters = first == " " ? 0 : 1
        while end < text.endIndex, text[end].isLetter || text[end].isNumber || text[end] == "'",
              !GhostTypingScript.isSpaceless(text[end]), letters < 4 || (first == " " && letters < 5) {
            letters += 1
            end = text.index(after: end)
        }
        return String(text[index..<end])
    }

    private func sleep(_ nanoseconds: UInt64) async throws {
        do { try await Task.sleep(nanoseconds: nanoseconds) } catch { throw LlamaRuntimeError.cancelled }
        if Task.isCancelled { throw LlamaRuntimeError.cancelled }
    }

    /// A fixed integer hash (splitmix64), so the same caret is always right or wrong.
    private static func mix(_ value: UInt64) -> UInt64 {
        var z = value &+ 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
