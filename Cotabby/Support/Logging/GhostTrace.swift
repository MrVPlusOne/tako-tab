import Foundation

/// File overview:
/// Records what the ghost shows, for the end-to-end check in `scripts/e2e/`.
///
/// Launch with `COTABBY_GHOST_TRACE=<path>` and every overlay change appends one JSON line to that
/// file: `{"t": <seconds since 1970>, "text": <the text shown>, "ends": <nothing more will follow>,
/// "cut": <the next piece does not fit the token limit>, "mode": "inline" or "mirror" (the card)}`
/// while a suggestion is up, or
/// `{"t": …, "hidden": <reason>}` once it is not. The check types into a test window and reads these
/// lines to assert what the user would see, so it is the presented state, after every hold and
/// fallback, not what the coordinator asked for. Without the variable nothing is opened or written.
enum GhostTrace {
    private static let writer: JSONLFileWriter? = ProcessInfo.processInfo.environment["COTABBY_GHOST_TRACE"]
        .map { JSONLFileWriter(fileName: "ghost-trace.jsonl", fileURL: URL(fileURLWithPath: $0)) }

    static func record(_ state: OverlayState, endsSuggestion: Bool, cutAtLimit: Bool) {
        guard let writer else { return }
        var line: [String: Any] = ["t": Date().timeIntervalSince1970]
        switch state {
        case .hidden(let reason):
            line["hidden"] = reason
        case .visible(let text, _, let mode):
            line["text"] = text
            if case .inline = mode { line["mode"] = "inline" } else { line["mode"] = "mirror" }
            line["ends"] = endsSuggestion
            line["cut"] = cutAtLimit
        }
        guard let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8)
        else { return }
        writer.write(json + "\n")
    }
}
