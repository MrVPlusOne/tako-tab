import XCTest
@testable import Cotabby

/// Finding a model's fill-in-the-middle tokens in its GGUF vocabulary.
final class FillInTheMiddleTokensTests: XCTestCase {
    func testFindsQwenStyleControlTokens() {
        let tokens = ["a", "fim", "<|fim_prefix|>", "<|fim_middle|>", "<|fim_suffix|>"]
        XCTAssertEqual(FillInTheMiddleTokens.find(tokens: tokens, types: [1, 1, 3, 3, 3]),
                       FillInTheMiddleTokens(prefix: 2, suffix: 4, middle: 3))
    }

    /// DeepSeek-Coder names the suffix "hole" and the middle "end".
    func testFindsDeepSeekSpelling() {
        let tokens = ["<｜fim▁begin｜>", "<｜fim▁hole｜>", "<｜fim▁end｜>"]
        XCTAssertEqual(FillInTheMiddleTokens.find(tokens: tokens, types: [3, 3, 3]),
                       FillInTheMiddleTokens(prefix: 0, suffix: 1, middle: 2))
    }

    /// Ordinary text pieces that read like the tokens, or an incomplete set, do not count.
    func testIgnoresNormalPiecesAndIncompleteSets() {
        let tokens = ["<|fim_prefix|>", "<|fim_middle|>", "<|fim_suffix|>"]
        XCTAssertNil(FillInTheMiddleTokens.find(tokens: tokens, types: [1, 1, 1]))
        XCTAssertNil(FillInTheMiddleTokens.find(tokens: Array(tokens.prefix(2)), types: [3, 3]))
    }

    /// A GGUF header with other metadata before and between the vocabulary arrays.
    func testReadsTheVocabularyFromAGGUFHeader() throws {
        var gguf = GGUFBuilder()
        gguf.string("general.architecture", "qwen35")
        gguf.uint32("general.quantization_version", 2)
        gguf.stringArray("tokenizer.ggml.tokens", ["a", "b", "<|fim_prefix|>", "<|fim_suffix|>", "<|fim_middle|>"])
        gguf.floatArray("tokenizer.ggml.scores", [0, 0, 0, 0, 0])
        gguf.int32Array("tokenizer.ggml.token_type", [1, 1, 3, 3, 3])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fim-\(UUID().uuidString).gguf")
        try gguf.data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(FillInTheMiddleTokens.find(inModelAt: url), FillInTheMiddleTokens(prefix: 2, suffix: 3, middle: 4))
    }

    func testAnUnreadableFileHasNoTokens() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fim-\(UUID().uuidString).gguf")
        try Data("GGUF\u{3}".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertNil(FillInTheMiddleTokens.find(inModelAt: url))
    }
}

/// Writes a GGUF version 3 header with metadata only (no tensors).
private struct GGUFBuilder {
    private var entries = Data()
    private var count: UInt64 = 0

    var data: Data {
        var out = Data("GGUF".utf8)
        out.append(le(UInt32(3)))
        out.append(le(UInt64(0)))
        out.append(le(count))
        out.append(entries)
        return out
    }

    mutating func string(_ key: String, _ value: String) { entry(key, type: 8) { $0.append(str(value)) } }
    mutating func uint32(_ key: String, _ value: UInt32) { entry(key, type: 4) { $0.append(le(value)) } }
    mutating func stringArray(_ key: String, _ values: [String]) {
        entry(key, type: 9) { data in
            data.append(le(UInt32(8)))
            data.append(le(UInt64(values.count)))
            values.forEach { data.append(str($0)) }
        }
    }
    mutating func int32Array(_ key: String, _ values: [Int32]) {
        entry(key, type: 9) { data in
            data.append(le(UInt32(5)))
            data.append(le(UInt64(values.count)))
            values.forEach { data.append(le(UInt32(bitPattern: $0))) }
        }
    }
    mutating func floatArray(_ key: String, _ values: [Float]) {
        entry(key, type: 9) { data in
            data.append(le(UInt32(6)))
            data.append(le(UInt64(values.count)))
            values.forEach { data.append(le($0.bitPattern)) }
        }
    }

    private mutating func entry(_ key: String, type: UInt32, value: (inout Data) -> Void) {
        entries.append(str(key))
        entries.append(le(type))
        value(&entries)
        count += 1
    }
}

/// A GGUF string: its UTF-8 length, then the bytes.
private func str(_ text: String) -> Data {
    var data = le(UInt64(text.utf8.count))
    data.append(Data(text.utf8))
    return data
}

private func le<T: FixedWidthInteger>(_ value: T) -> Data {
    withUnsafeBytes(of: value.littleEndian) { Data($0) }
}
