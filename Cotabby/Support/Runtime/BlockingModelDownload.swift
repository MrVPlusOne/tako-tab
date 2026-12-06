import Foundation

/// The model download Tako Tab is waiting on before it can suggest anything, so the menu bar icon
/// and menu can say so instead of looking ready (Jiayi, Dec 5: on a fresh install only Settings
/// showed that the model was still downloading).
struct BlockingModelDownload: Equatable {
    let model: DownloadableRuntimeModel
    let state: ModelDownloadState

    /// Returns the download to report, or nil when suggestions do not wait on one: another engine
    /// is selected, a local model is already loaded (downloading a second model blocks nothing),
    /// or no catalog model is downloading, paused, or failed. The selected model wins when several
    /// transfers qualify.
    static func current(
        engine: SuggestionEngineKind,
        runtimeState: RuntimeBootstrapState,
        selectedModelFilename: String?,
        downloads: [(model: DownloadableRuntimeModel, state: ModelDownloadState)]
    ) -> BlockingModelDownload? {
        guard engine == .llamaOpenSource else { return nil }
        if case .ready = runtimeState { return nil }
        let pending = downloads.filter { download in
            switch download.state {
            case .downloading, .paused, .failed: true
            case .idle, .downloaded: false
            }
        }
        let chosen = pending.first { $0.model.filename == selectedModelFilename } ?? pending.first
        return chosen.map { BlockingModelDownload(model: $0.model, state: $0.state) }
    }
}

extension ModelDownloadManager {
    /// Every catalog model with its current transfer state, for `BlockingModelDownload.current`.
    var catalogDownloads: [(model: DownloadableRuntimeModel, state: ModelDownloadState)] {
        models.map { ($0, state(for: $0)) }
    }
}
