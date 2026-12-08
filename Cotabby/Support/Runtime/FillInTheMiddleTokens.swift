import Foundation

/// File overview:
/// The loaded model's fill-in-the-middle (FIM) tokens, found in its GGUF vocabulary. The engine
/// only tokenizes plain text, so the runtime inserts these IDs itself where a
/// `FillInTheMiddlePrompt` marks them. A model without them (Gemma 4, for one) cannot use the FIM
/// prompt, and Settings says so.
///
/// Reading the vocabulary here, rather than asking the native engine, keeps the pinned
/// CotabbyInference unchanged: a GGUF file starts with its metadata, including every token's text
/// and type, so a forward read of the header finds them.
nonisolated struct FillInTheMiddleTokens: Equatable, Sendable {
    let prefix: Int32
    let suffix: Int32
    let middle: Int32

    /// Known spellings of the three tokens, each as prefix, suffix, middle: Qwen and CodeGemma,
    /// StarCoder, DeepSeek-Coder (whose "hole" is the suffix and "end" the middle).
    static let knownNames: [[String]] = [
        ["<|fim_prefix|>", "<|fim_suffix|>", "<|fim_middle|>"],
        ["<fim_prefix>", "<fim_suffix>", "<fim_middle>"],
        ["<｜fim▁begin｜>", "<｜fim▁hole｜>", "<｜fim▁end｜>"]
    ]

    /// The tokens in a vocabulary given as token texts and GGUF token types, when all three of one
    /// known spelling are present as control or user-defined tokens (types 3 and 4), so ordinary
    /// text pieces that happen to read "<fim_prefix>" do not count.
    static func find(tokens: [String], types: [Int32]) -> FillInTheMiddleTokens? {
        var special: [String: Int32] = [:]
        for (index, text) in tokens.enumerated() where text.contains("fim") {
            let type = index < types.count ? types[index] : 0
            if type == 3 || type == 4 { special[text] = Int32(index) }
        }
        for names in knownNames {
            let ids = names.compactMap { special[$0] }
            if ids.count == 3 { return FillInTheMiddleTokens(prefix: ids[0], suffix: ids[1], middle: ids[2]) }
        }
        return nil
    }

    /// The tokens of the GGUF model at `url`, or nil when it has none or its header cannot be read.
    static func find(inModelAt url: URL) -> FillInTheMiddleTokens? {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
        var reader = GGUFVocabularyReader(data: data)
        guard let vocabulary = reader.read() else { return nil }
        return find(tokens: vocabulary.tokens, types: vocabulary.types)
    }
}

/// Reads `tokenizer.ggml.tokens` and `tokenizer.ggml.token_type` from a GGUF header (format
/// versions 2 and 3, little-endian). Every other metadata value is skipped by its type; the tensor
/// data after the metadata is never touched.
nonisolated struct GGUFVocabularyReader {
    private let data: Data
    private var offset: Int

    init(data: Data) {
        self.data = data
        offset = data.startIndex
    }

    mutating func read() -> (tokens: [String], types: [Int32])? {
        guard readBytes(4) == Data("GGUF".utf8), let version = readUInt32(), version >= 2,
              readUInt64() != nil, let entryCount = readUInt64() else { return nil }
        var tokens: [String]?
        var types: [Int32]?
        for _ in 0 ..< entryCount {
            guard let key = readString(), let type = readUInt32() else { return nil }
            switch key {
            case "tokenizer.ggml.tokens":
                guard let values = readArray(type: type, elementType: 8, read: { $0.readString() }) else { return nil }
                tokens = values
            case "tokenizer.ggml.token_type":
                guard let values = readArray(type: type, elementType: 5, read: { $0.readUInt32().map { Int32(bitPattern: $0) } })
                else { return nil }
                types = values
            default:
                guard skipValue(type: type) else { return nil }
            }
            if let tokens, let types { return (tokens, types) }
        }
        return tokens.map { ($0, types ?? []) }
    }

    /// An array value of `elementType`, read element by element; nil when the value is not one.
    private mutating func readArray<Element>(
        type: UInt32, elementType: UInt32, read: (inout Self) -> Element?
    ) -> [Element]? {
        guard type == 9, readUInt32() == elementType, let length = readUInt64() else { return nil }
        var values: [Element] = []
        values.reserveCapacity(Int(min(length, 1 << 20)))
        for _ in 0 ..< length {
            guard let value = read(&self) else { return nil }
            values.append(value)
        }
        return values
    }

    /// Byte sizes of the fixed-size value types (GGUF type codes 0-7 and 10-12).
    private static let fixedSizes: [UInt32: Int] = [0: 1, 1: 1, 2: 2, 3: 2, 4: 4, 5: 4, 6: 4, 7: 1, 10: 8, 11: 8, 12: 8]

    private mutating func skipValue(type: UInt32) -> Bool {
        if let size = Self.fixedSizes[type] { return readBytes(size) != nil }
        switch type {
        case 8:
            return readString() != nil
        case 9:
            guard let elementType = readUInt32(), let length = readUInt64() else { return false }
            if let size = Self.fixedSizes[elementType] {
                let (bytes, overflow) = Int(clamping: length).multipliedReportingOverflow(by: size)
                return !overflow && readBytes(bytes) != nil
            }
            for _ in 0 ..< length {
                guard skipValue(type: elementType) else { return false }
            }
            return true
        default:
            return false
        }
    }

    private mutating func readBytes(_ count: Int) -> Data? {
        guard count >= 0, count <= data.endIndex - offset else { return nil }
        defer { offset += count }
        return data[offset ..< offset + count]
    }

    private mutating func readUInt32() -> UInt32? {
        readBytes(4).map { $0.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian }
    }

    private mutating func readUInt64() -> UInt64? {
        readBytes(8).map { $0.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }.littleEndian }
    }

    private mutating func readString() -> String? {
        guard let length = readUInt64(), let bytes = readBytes(Int(clamping: length)) else { return nil }
        return String(bytes: bytes, encoding: .utf8) ?? ""
    }
}
