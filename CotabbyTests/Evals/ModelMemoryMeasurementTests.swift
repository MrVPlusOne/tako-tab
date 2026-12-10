import Darwin
import Foundation
import XCTest
@testable import Cotabby

/// Opt-in measurement of how much memory each local model takes while it suggests, for the
/// memory figures the catalog and onboarding show.
///
/// llama.cpp maps the GGUF file instead of reading it into the app's own memory, so Activity
/// Monitor's figure for the app (its physical footprint) leaves the model's weights out: the weights
/// are file pages the system keeps resident while the model runs. The real cost of a model is
/// therefore what it adds to the footprint (context cache, compute buffers) plus its resident file
/// pages. Each model is loaded the way the app loads it, reads a long prompt twice, and is measured
/// before it is released. Run with `TEST_RUNNER_COTABBY_MEMORY_MODELS=<gguf>:<gguf>...`
/// `TEST_RUNNER_COTABBY_MEMORY_OUT=<out.json>` and
/// `-only-testing:CotabbyTests/ModelMemoryMeasurementTests`.
@MainActor
final class ModelMemoryMeasurementTests: XCTestCase {
    func testMeasureEachModel() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let models = environment["COTABBY_MEMORY_MODELS"], let outputPath = environment["COTABBY_MEMORY_OUT"] else {
            throw XCTSkip("Set TEST_RUNNER_COTABBY_MEMORY_MODELS and _OUT")
        }
        // About 3,000 tokens of plain prose: as long as the app's prompts get, so every layer and
        // the context cache are in use.
        let prompt = String(repeating: "The quarterly report covers revenue, hiring and the plans for next year. ", count: 220)
        var rows: [[String: Any]] = []
        for path in models.split(separator: ":").map(String.init) {
            let model = URL(fileURLWithPath: path)
            let before = Self.vmInfo()
            let defaults = LlamaRuntimeConfiguration.default
            let manager = LlamaRuntimeManager(
                configuration: LlamaRuntimeConfiguration(
                    runtimeDirectoryPath: model.deletingLastPathComponent().path, preferredModelNames: [model.lastPathComponent],
                    contextWindowTokens: defaults.contextWindowTokens, batchSize: defaults.batchSize, gpuLayerCount: defaults.gpuLayerCount
                ),
                runtimeLocator: BundledRuntimeLocator()
            )
            try await manager.prepare()
            var options = LlamaGenerationOptions(
                maxPredictionTokens: 12, temperature: 0.1, topK: 20, topP: 0.7, minP: 0.08, repetitionPenalty: 1.05, seed: 42
            )
            options.singleLine = true
            for variant in [prompt, prompt + "Next quarter"] {
                _ = try await manager.generate(prompt: variant, options: options, onPartialRawText: nil)
            }
            let loaded = Self.vmInfo()
            let fileBytes = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
            rows.append([
                "model": model.lastPathComponent,
                "fileBytes": fileBytes,
                "residentFileBytes": Self.residentBytes(ofFileAt: path),
                "footprintAddedBytes": Int(loaded.footprint) - Int(before.footprint),
                "residentAddedBytes": Int(loaded.resident) - Int(before.resident),
                "footprintBytes": loaded.footprint
            ])
            manager.shutdownSync(timeoutSeconds: 10)
        }
        let data = try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: outputPath))
    }

    /// This process's physical footprint (Activity Monitor's figure) and resident size (which also
    /// counts resident pages of mapped files).
    private static func vmInfo() -> (footprint: UInt64, resident: UInt64) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? (info.phys_footprint, info.resident_size) : (0, 0)
    }

    /// How many bytes of the file are in memory now, from `mincore` over a fresh read-only mapping
    /// (which shares the pages the model's own mapping keeps resident).
    private static func residentBytes(ofFileAt path: String) -> Int {
        let descriptor = open(path, O_RDONLY)
        guard descriptor >= 0 else { return 0 }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_size > 0 else { return 0 }
        let length = Int(status.st_size)
        guard let mapping = mmap(nil, length, PROT_READ, MAP_SHARED, descriptor, 0), mapping != MAP_FAILED else { return 0 }
        defer { munmap(mapping, length) }
        let page = Int(getpagesize())
        var pages = [CChar](repeating: 0, count: (length + page - 1) / page)
        guard mincore(mapping, length, &pages) == 0 else { return 0 }
        return pages.filter { $0 & CChar(MINCORE_INCORE) != 0 }.count * page
    }
}
