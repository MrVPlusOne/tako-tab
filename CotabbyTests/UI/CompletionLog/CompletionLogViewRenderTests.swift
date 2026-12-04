import AppKit
import SwiftUI
import XCTest
@testable import Cotabby

/// Pictures of the "Recent Completions" window, to look at its layout without opening the app or
/// touching the user's log. Opt-in: `TEST_RUNNER_COTABBY_RENDER_OUT=<folder>` writes
/// `completion-log-light.png` and `-dark.png` there. With `TEST_RUNNER_COTABBY_RENDER_LOG=<a
/// CompletionLog folder>` it shows a copy of that log's records instead of the built-in examples,
/// and `TEST_RUNNER_COTABBY_RENDER_SELECT=<record id prefix>` puts that record first (selected).
/// Run with `-only-testing:CotabbyTests/CompletionLogViewRenderTests`.
@MainActor
final class CompletionLogViewRenderTests: XCTestCase {
    func test_renderTheWindowInLightAndDark() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let out = environment["COTABBY_RENDER_OUT"] else { throw XCTSkip("Set TEST_RUNNER_COTABBY_RENDER_OUT") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        if let log = environment["COTABBY_RENDER_LOG"] {
            try copyRecords(from: URL(fileURLWithPath: log), to: directory, selecting: environment["COTABBY_RENDER_SELECT"])
        }
        let store = CompletionLogStore(directory: directory)
        if environment["COTABBY_RENDER_LOG"] == nil {
            for record in Self.examples.reversed() { store.add(record, screenshot: nil) }
        }
        let replayer = CompletionReplayer(runtimeManager: LlamaRuntimeManager(), store: store)
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let image = try await render(CompletionLogView(store: store, replayer: replayer), appearance: appearance)
            try image.write(to: URL(fileURLWithPath: out).appendingPathComponent("completion-log-\(name).png"))
        }
    }

    /// The window's content drawn offscreen at 2x, after SwiftUI has laid it out and selected the
    /// first record.
    private func render(_ view: some View, appearance: NSAppearance.Name) async throws -> Data {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1100, height: 760),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.appearance = NSAppearance(named: appearance)
        window.contentViewController = NSHostingController(rootView: view)
        window.setContentSize(CGSize(width: 1100, height: 760))
        window.orderBack(nil)
        for _ in 0..<10 {
            try await Task.sleep(nanoseconds: 100_000_000)
            window.contentView?.layoutSubtreeIfNeeded()
        }
        let content = try XCTUnwrap(window.contentView)
        let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        bitmap.size = content.bounds.size
        content.cacheDisplay(in: content.bounds, to: bitmap)
        window.orderOut(nil)
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    private func copyRecords(from log: URL, to directory: URL, selecting prefix: String?) throws {
        let manager = FileManager.default
        for folder in ["recent", "saved"] {
            let source = log.appendingPathComponent(folder)
            guard manager.fileExists(atPath: source.path) else { continue }
            try manager.createDirectory(at: directory.appendingPathComponent(folder), withIntermediateDirectories: true)
            for file in try manager.contentsOfDirectory(atPath: source.path) where file.hasSuffix(".json") {
                var data = try Data(contentsOf: source.appendingPathComponent(file))
                if let prefix, file.hasPrefix(prefix),
                   var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    object["lastSeenAt"] = ISO8601DateFormatter().string(from: Date())
                    data = try JSONSerialization.data(withJSONObject: object)
                }
                try data.write(to: directory.appendingPathComponent(folder).appendingPathComponent(file))
            }
        }
    }

    /// A suggestion taken for two words then left, one taken whole, one not known yet, one wrong
    /// from its first word, and one where nothing was shown.
    private static var examples: [CompletionRecord] {
        func example(
            typed: String, shown: String?, displayed: String? = nil, accepted: String = "", typedNext: String?,
            firstWord: Int?, total: Int, tokens: [GenerationTrace.Token] = [], refills: [CompletionRecord.Refill]? = nil
        ) -> CompletionRecord {
            var record = CompletionRecord(
                id: UUID().uuidString, dedupeKey: UUID().uuidString, createdAt: Date(), lastSeenAt: Date(),
                applicationName: "Takode", bundleIdentifier: "com.google.Chrome.app.takode", windowTitle: nil,
                prompt: "Format: web text; App: Takode\n\n" + typed,
                inputs: .init(typedText: typed, textAfterCaret: "", lengthPreset: "6 tokens"),
                settings: .init(model: "Qwen3.5-2B-Base.i1-Q6_K.gguf", temperature: 0.1, topK: 20, topP: 0.7, minP: 0.08,
                                repetitionPenalty: 1, maxTokens: 9),
                output: .init(raw: shown ?? "", shown: shown, hiddenReason: shown == nil ? "low certainty" : nil,
                              latencyMilliseconds: total, firstWordMilliseconds: firstWord,
                              trace: GenerationTrace(
                                  tokens: tokens,
                                  stopReason: "budget_exhausted", promptTokens: 1103, reusedPromptTokens: 1101,
                                  certaintyFloor: 0.15
                              ))
            )
            record.outcome.displayedText = displayed
            record.outcome.acceptedText = accepted
            record.outcome.typedNext = typedNext
            record.outcome.refillParts = refills
            return record
        }
        return [
            example(
                typed: "ok so hopefully with these fixes the implementation now will finally work",
                shown: " on the real", displayed: " on the real keyboard. I'll try", accepted: " on the",
                typedNext: " on the keyboard now. I'll", firstWord: 31, total: 109,
                tokens: [(" on", 0.15), (" the", 0.31), (" real", 0.25), (" keyboard", 0.53), (".", 0.18), (" I", 0.07),
                         ("'ll", 0.16), (" try", 0.06), (" it", 0.24)].enumerated().map { index, token in
                    GenerationTrace.Token(text: token.0, probability: token.1, milliseconds: 29 + 9 * index)
                },
                refills: [.init(text: " it now", milliseconds: 42, resumedInPlace: true)]
            ),
            example(typed: "and be super pl", shown: "easant to use.", accepted: "easant to use.", typedNext: "easant to use. Thanks",
                    firstWord: 24, total: 76),
            example(typed: "will finally work flawlessly and be", shown: " able to handle", typedNext: nil, firstWord: 40, total: 84),
            example(typed: "will finally work flawlessly and be supe", shown: "r easy to debug.", typedNext: "r pleasant to use.",
                    firstWord: 35, total: 127),
            example(typed: "will finally work flawlessly", shown: nil, typedNext: " and be super", firstWord: nil, total: 54)
        ]
    }
}
