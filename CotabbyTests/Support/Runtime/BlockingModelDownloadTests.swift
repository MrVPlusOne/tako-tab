import XCTest
@testable import Cotabby

/// Pins when the menu bar says suggestions are waiting on a model download: only for the local
/// engine, only while no model is loaded, and preferring the selected model's transfer.
@MainActor
final class BlockingModelDownloadTests: XCTestCase {
    private let qwen = RuntimeModelCatalog.downloadableModels.first { $0.filename == "Qwen3.5-2B-Base.i1-Q6_K.gguf" }!
    private let gemma = RuntimeModelCatalog.downloadableModels.first { $0.filename == "gemma-4-E4B.i1-Q4_K_M.gguf" }!

    private func current(
        engine: SuggestionEngineKind = .llamaOpenSource,
        runtimeState: RuntimeBootstrapState = .idle,
        selected: String? = nil,
        _ downloads: [(model: DownloadableRuntimeModel, state: ModelDownloadState)]
    ) -> BlockingModelDownload? {
        BlockingModelDownload.current(
            engine: engine,
            runtimeState: runtimeState,
            selectedModelFilename: selected,
            downloads: downloads
        )
    }

    func testFreshInstallDownloadBlocksSuggestions() {
        let downloading = ModelDownloadState.downloading(progress: 0.4, speedFormatted: "12 MB/s")
        XCTAssertEqual(
            current([(qwen, downloading), (gemma, .idle)]),
            BlockingModelDownload(model: qwen, state: downloading)
        )
    }

    func testPausedAndFailedDownloadsStillBlock() {
        XCTAssertEqual(current([(qwen, .paused(progress: 0.2))])?.state, .paused(progress: 0.2))
        XCTAssertEqual(current([(qwen, .failed("Network failed"))])?.state, .failed("Network failed"))
    }

    func testLoadedModelMeansNothingBlocks() {
        // Downloading a second model while one is loaded does not stop suggestions.
        XCTAssertNil(current(runtimeState: .ready("Qwen3.5 2B ready"), [(gemma, .downloading(progress: 0.1))]))
    }

    func testOtherEnginesNeverWaitOnALocalDownload() {
        XCTAssertNil(current(engine: .appleIntelligence, [(qwen, .downloading(progress: 0.1))]))
        XCTAssertNil(current(engine: .openAICompatible, [(qwen, .downloading(progress: 0.1))]))
    }

    func testNoTransferMeansNothingBlocks() {
        XCTAssertNil(current([(qwen, .idle), (gemma, .downloaded)]))
    }

    func testSelectedModelWinsOverOtherTransfers() {
        let result = current(
            selected: gemma.filename,
            [(qwen, .downloading(progress: 0.5)), (gemma, .downloading(progress: 0.1))]
        )
        XCTAssertEqual(result?.model, gemma)
    }
}
