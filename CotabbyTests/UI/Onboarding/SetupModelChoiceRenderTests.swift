import AppKit
import SwiftUI
import XCTest
@testable import Cotabby

/// Pictures of the setup step's model choice and of the menu's model-download card, to check their
/// layout without a fresh install. Opt-in: `TEST_RUNNER_COTABBY_RENDER_OUT=<folder>` writes
/// `setup-<memory>-<appearance>.png` and `download-<state>-<appearance>.png` there. Run with
/// `-only-testing:CotabbyTests/SetupModelChoiceRenderTests`.
@MainActor
final class SetupModelChoiceRenderTests: XCTestCase {
    func test_renderSetupStepAndDownloadCard() async throws {
        guard let out = ProcessInfo.processInfo.environment["COTABBY_RENDER_OUT"] else {
            throw XCTSkip("Set TEST_RUNNER_COTABBY_RENDER_OUT")
        }
        let folder = URL(fileURLWithPath: out)
        let modelDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: modelDirectory) }
        let downloads = ModelDownloadManager(runtimeDirectoryURL: modelDirectory)
        let availability = FoundationModelAvailabilityService()
        let qwen = try XCTUnwrap(RuntimeModelCatalog.downloadableModels.first { $0.filename == "Qwen3.5-2B-Base.i1-Q6_K.gguf" })

        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            for gigabytes in [8, 36] {
                let step = WelcomeTemplateStepView(
                    modelDownloadManager: downloads,
                    foundationModelAvailabilityService: availability,
                    hardware: HardwareCapability(physicalMemoryBytes: UInt64(gigabytes) << 30),
                    selectedEngine: .llamaOpenSource,
                    selectedTemplate: nil,
                    onSelectEngine: { _ in },
                    onSelect: { _ in }
                )
                .padding(24)
                .frame(width: 560, height: 760, alignment: .top)
                .background(Color(nsColor: .windowBackgroundColor))
                let image = try await render(step, size: CGSize(width: 560, height: 760), appearance: appearance)
                try image.write(to: folder.appendingPathComponent("setup-\(gigabytes)gb-\(name).png"))
            }
            let states: [(String, ModelDownloadState)] = [
                ("downloading", .downloading(progress: 0.42, speedFormatted: "23.4 MB/s", etaFormatted: "39s")),
                ("paused", .paused(progress: 0.42)),
                ("failed", .failed("The network connection was lost."))
            ]
            for (stateName, state) in states {
                let card = MenuBarModelDownloadCard(download: BlockingModelDownload(model: qwen, state: state), onResume: {})
                    .padding(16)
                    .frame(width: 340, height: 110)
                    .background(Color(nsColor: .windowBackgroundColor))
                let image = try await render(card, size: CGSize(width: 340, height: 110), appearance: appearance)
                try image.write(to: folder.appendingPathComponent("download-\(stateName)-\(name).png"))
            }
        }
    }

    /// The view drawn offscreen at the screen's scale after SwiftUI has laid it out.
    private func render(_ view: some View, size: CGSize, appearance: NSAppearance.Name) async throws -> Data {
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        window.contentViewController = NSHostingController(rootView: view)
        window.setContentSize(size)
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
}
