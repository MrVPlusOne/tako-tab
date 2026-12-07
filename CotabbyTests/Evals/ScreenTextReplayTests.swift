import ImageIO
import XCTest
@testable import Cotabby

/// Opt-in replay of the screen-text pipeline on screen captures stored in the completion log: OCR
/// on each stored picture, then `ScreenshotContextGenerator.screenText` with the field geometry
/// recorded beside it. A change to how screen text is chosen can then be compared on the user's
/// own screens, before and after, and fed to phrase_eval.
///
/// `scripts/completion_log.py screen-input` writes the input list, and `rescreen` puts the output
/// into a phrase_eval corpus. Run with
/// `TEST_RUNNER_COTABBY_SCREEN_REPLAY=<input.json> TEST_RUNNER_COTABBY_SCREEN_REPLAY_OUT=<out.json>`
/// and `-only-testing:CotabbyTests/ScreenTextReplayTests`. `TEST_RUNNER_COTABBY_SCREEN_REPLAY_LINES`
/// also writes each capture's OCR lines with their boxes, for studying the selection offline.
/// `TEST_RUNNER_COTABBY_SCREEN_REPLAY_LANGUAGES` names the languages the user writes in, comma
/// separated as Settings stores them ("English,Simplified Chinese"): OCR reads only the scripts of
/// those languages (`OCRRecognitionLanguages`), and the test host has none set, so without it
/// Chinese on a stored capture comes back as Latin garbage.
@MainActor
final class ScreenTextReplayTests: XCTestCase {
    /// One stored capture: the picture, the field's text at the time, and where the field was.
    private struct Capture: Decodable {
        let id: String
        let image: String
        let fieldText: String
        let geometry: CompletionRecord.ScreenGeometry
    }

    func testReplayStoredCaptures() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let input = environment["COTABBY_SCREEN_REPLAY"], let output = environment["COTABBY_SCREEN_REPLAY_OUT"] else {
            throw XCTSkip("Set TEST_RUNNER_COTABBY_SCREEN_REPLAY and TEST_RUNNER_COTABBY_SCREEN_REPLAY_OUT")
        }
        let captures = try JSONDecoder().decode([Capture].self, from: Data(contentsOf: URL(fileURLWithPath: input)))
        // The argument domain is in memory only and outranks the test host's saved defaults, so
        // the extractor reads these languages without anything being written to disk.
        let defaults = UserDefaults.standard
        let previousArguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(previousArguments, forName: UserDefaults.argumentDomain) }
        if let languages = environment["COTABBY_SCREEN_REPLAY_LANGUAGES"] {
            var replay = previousArguments
            replay["cotabbyResponseLanguages"] = languages.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            defaults.setVolatileDomain(replay, forName: UserDefaults.argumentDomain)
        }
        // `TEST_RUNNER_COTABBY_SCREEN_REPLAY_MAX_CHARS` keeps more screen text than the product's
        // 4,000 characters, for experiments with a longer prompt.
        let base = VisualContextConfiguration.local
        let configuration = environment["COTABBY_SCREEN_REPLAY_MAX_CHARS"].flatMap(Int.init).map {
            VisualContextConfiguration(
                snapshotDimension: base.snapshotDimension, maxImageDimension: base.maxImageDimension,
                minRecognizedCharacterCount: base.minRecognizedCharacterCount,
                maxRecognizedCharacters: max(base.maxRecognizedCharacters, $0), maxSummaryCharacters: $0,
                capturesEntireWindow: base.capturesEntireWindow
            )
        } ?? base
        let extractor = ScreenTextExtractor(
            maxImageDimension: configuration.maxImageDimension,
            maxRecognizedCharacters: configuration.maxRecognizedCharacters
        )
        var texts: [String: String] = [:]
        var recognized: [String: [[String: Any]]] = [:]
        for capture in captures {
            guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: capture.image) as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                XCTFail("Unreadable capture \(capture.image)")
                continue
            }
            let lines = try await extractor.extractText(from: image).lines
            recognized[capture.id] = lines.map { line in
                let box = line.boundingBox ?? .zero
                return ["text": line.text, "confidence": line.confidence,
                        "box": [box.minX, box.minY, box.width, box.height]]
            }
            texts[capture.id] = ScreenshotContextGenerator.screenText(
                lines: lines, fieldText: capture.fieldText, geometry: capture.geometry, configuration: configuration
            )
        }
        let data = try JSONSerialization.data(withJSONObject: texts, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: output))
        if let linesOutput = environment["COTABBY_SCREEN_REPLAY_LINES"] {
            try JSONSerialization.data(withJSONObject: recognized, options: [.sortedKeys])
                .write(to: URL(fileURLWithPath: linesOutput))
        }
    }
}
