import AppKit
import SwiftUI

/// File overview:
/// The "Recent Completions" window: the last completions and every saved one on the left (older
/// ones kept for evaluation under Kept); on the right, what one completion was given, what the
/// model did token by token, what was shown, what the user typed next, and controls to save it
/// with a comment, copy it for an AI, or replay it.
struct CompletionLogView: View {
    @ObservedObject var store: CompletionLogStore
    let replayer: CompletionReplayer

    enum Filter: String, CaseIterable, Identifiable {
        case recent = "Recent"
        case kept = "Kept"
        case saved = "Saved"
        var id: String { rawValue }
    }

    @State private var filter: Filter = .recent
    @State private var selection: String?

    private var visible: [CompletionRecord] {
        switch filter {
        case .recent: store.records.filter { $0.folder != .kept }
        case .kept: store.records.filter { $0.folder == .kept }
        case .saved: store.records.filter(\.saved)
        }
    }

    private var counts: String {
        let folders = store.records.map(\.folder)
        return [CompletionRecord.Folder.recent, .kept, .saved]
            .map { folder in "\(folders.filter { $0 == folder }.count) \(folder.rawValue)" }
            .joined(separator: " · ")
    }

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                Picker("", selection: $filter) {
                    ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(8)
                List(visible, selection: $selection) { record in
                    CompletionRowView(record: record).tag(record.id)
                }
                HStack {
                    Text(counts)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Show Folder") { NSWorkspace.shared.open(store.directory) }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
                .padding(8)
            }
            .frame(minWidth: 300, idealWidth: 360, maxWidth: 480)
            Group {
                if let selection, let record = store.record(withID: selection) {
                    CompletionDetailView(record: record, store: store, replayer: replayer)
                        .id(record.id)
                } else {
                    Text("Select a completion. Press ⌃⌥B while typing to save the latest one.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 480)
        }
        .onAppear { selection = selection ?? visible.first?.id }
    }
}

private struct CompletionRowView: View {
    let record: CompletionRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                if record.saved { Image(systemName: "star.fill").foregroundStyle(.yellow) }
                Text(record.applicationName).font(.caption.weight(.semibold))
                Text(record.lastSeenAt, style: .relative).font(.caption).foregroundStyle(.secondary)
                if record.seenCount > 1 { Text("×\(record.seenCount)").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                LatencyLabel(output: record.output)
            }
            if let search = record.pinyin {
                Text("Pinyin · \(search.keys) · \(search.reading?.rawValue ?? "no match")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            SuggestionPartsText(record: record, typedSuffix: 40)
                .font(.system(.callout, design: .monospaced))
                .lineLimit(2)
            if let typed = record.outcome.typedNext {
                Text("kept: " + typed.trimmingCharacters(in: .whitespacesAndNewlines))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}

/// Time to the first word as the main number (the wait before the ghost had something to take),
/// with the whole decode beside it. Records without a first-word time show the whole decode alone.
private struct LatencyLabel: View {
    let output: CompletionRecord.Output

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if let firstWord = output.firstWordMilliseconds {
                Text("\(firstWord) ms").font(.caption.monospacedDigit().weight(.semibold))
                Text("total \(output.latencyMilliseconds) ms").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            } else {
                Text("\(output.latencyMilliseconds) ms").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .help(output.firstWordMilliseconds == nil
              ? "Whole decode; the first word's time was not recorded"
              : "Time to the first word; total is the whole decode, lookahead included")
    }
}

/// The text before the caret, then the suggestion colored part by part (`CompletionRecord.parts`):
/// green where the text the user kept has it, orange and struck through where they took it and
/// then removed it, red and struck through where they went on differently without taking it,
/// plain where it is not known yet. In a selected row the colors would vanish into the selection, so there the parts are
/// tinted behind instead.
private struct SuggestionPartsText: View {
    let record: CompletionRecord
    let typedSuffix: Int
    var emphasized = false
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        Text(attributed)
    }

    private var attributed: AttributedString {
        var text = AttributedString("…" + String(record.inputs.typedText.suffix(typedSuffix)))
        text.foregroundColor = .secondary
        let parts = record.parts
        guard !parts.isEmpty else {
            var none = AttributedString(record.output.shown == nil ? "  ∅" : (record.output.shown ?? ""))
            none.foregroundColor = .red
            return text + none
        }
        let selected = prominence == .increased
        for part in parts {
            var piece = AttributedString(part.text)
            if emphasized { piece.inlinePresentationIntent = .stronglyEmphasized }
            let color = Self.color(part.outcome)
            // Struck through as well as red, so a rejected part does not rest on color alone (red
            // and green look alike to many colorblind readers).
            if part.outcome == .rejected || part.outcome == .removed { piece.strikethroughStyle = .single }
            if selected {
                piece.backgroundColor = color?.opacity(0.55)
            } else {
                piece.foregroundColor = color ?? .primary
            }
            text += piece
        }
        return text
    }

    static func color(_ outcome: CompletionRecord.PartOutcome) -> Color? {
        switch outcome {
        case .accepted: .green
        case .removed: .orange
        case .rejected: .red
        case .unknown: nil
        }
    }
}

private struct CompletionDetailView: View {
    let record: CompletionRecord
    @ObservedObject var store: CompletionLogStore
    let replayer: CompletionReplayer

    @State private var comment = ""
    @State private var tokenLimit = 6
    @State private var maxTokens = 12
    @State private var editsPrompt = false
    @State private var editedPrompt = ""
    /// File name of the installed model the replay runs on.
    @State private var replayModel = ""
    @State private var replayError: String?
    @State private var isReplaying = false
    /// Bumped by ⌘F to open the prompt's find bar.
    @State private var promptFindRequests = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                saveControls
                section("What was shown") { shownBlock }
                section("Latency") { latencyBlock }
                if let trace = record.output.trace {
                    section("Tokens (probability, decoded at)") { TokenFlowView(trace: trace) }
                }
                section(record.promptFormatTitle) {
                    PromptTextView(record: record, findRequests: promptFindRequests)
                        .frame(height: 420)
                } accessory: {
                    Button { promptFindRequests += 1 } label: { Label("Find", systemImage: "magnifyingglass") }
                        .keyboardShortcut("f")
                        .buttonStyle(.borderless)
                        .help("Find in the prompt (⌘F); Return and ⇧Return step through the matches")
                }
                if let url = store.imageURL(for: record), let image = NSImage(contentsOf: url) {
                    section("Screen capture") {
                        Image(nsImage: image).resizable().scaledToFit()
                            .frame(maxHeight: 360)
                            .onTapGesture { NSWorkspace.shared.open(url) }
                    }
                }
                section("Replay") { replayControls }
            }
            .padding(16)
        }
        .onAppear {
            comment = record.comment
            tokenLimit = record.tokenLimit
            maxTokens = record.settings.maxTokens
            editedPrompt = record.prompt
            replayModel = replayer.currentModel ?? ""
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(record.applicationName)\(record.windowTitle.map { " · \($0)" } ?? "")").font(.headline)
            Text(record.createdAt.formatted(date: .abbreviated, time: .standard)
                + (record.seenCount > 1 ? " · seen \(record.seenCount)×" : ""))
                .font(.caption).foregroundStyle(.secondary)
            Text(runSummary).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var runSummary: String {
        var parts = [record.settings.model ?? "model unknown"]
        if let trace = record.output.trace {
            parts.append("prompt \(trace.promptTokens) tokens, \(trace.reusedPromptTokens) from cache")
            if let reason = trace.rebuildReason {
                parts.append("reread: \(reason)")
            }
            parts.append("stopped: \(trace.stopReason)")
        }
        return parts.joined(separator: " · ")
    }

    private var saveControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button {
                    store.update(record.id) { record in
                        record.saved.toggle()
                        record.savedAt = record.saved ? Date() : nil
                    }
                } label: {
                    Label(record.saved ? "Saved" : "Save", systemImage: record.saved ? "star.fill" : "star")
                }
                Button("Copy as Markdown") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(record.markdown, forType: .string)
                }
                Spacer()
                Button("Delete", role: .destructive) { store.delete(record.id) }
            }
            TextField("Comment (why this one is interesting)", text: $comment, axis: .vertical)
                .lineLimit(1...4)
                .onSubmit(saveComment)
                .onChange(of: comment) { _, _ in saveComment() }
        }
    }

    private func saveComment() {
        let text = comment
        store.update(record.id) { $0.comment = text }
    }

    private var shownBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            SuggestionPartsText(record: record, typedSuffix: 240, emphasized: true)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
            if let search = record.pinyin {
                let scheme = search.scheme == .fullPinyin ? "Full pinyin" : "Sogou Shuangpin"
                Text("\(scheme) · \(search.keys) · \(search.reading?.rawValue ?? "no match")")
                if let matched = search.matched { Text("Matched: " + matched).font(.caption) }
                if let unit = search.nextTab { Text("Next Tab: " + unit).font(.caption) }
            }
            if record.output.shown == nil {
                Text("Nothing shown: \(record.output.hiddenReason ?? "no reason recorded")").foregroundStyle(.red)
            } else {
                partsLegend
            }
            Text("Raw output: \(record.output.raw.debugDescription)").font(.caption.monospaced()).foregroundStyle(.secondary)
            if !record.outcome.acceptedText.isEmpty {
                Text("Accepted with Tab: \(record.outcome.acceptedText.debugDescription)").font(.caption.monospaced())
            }
            if let savings = record.tabSavings {
                Text("Tab saved \(savings.keystrokesSaved) keystrokes: the characters kept from "
                    + "\(savings.tabPresses) Tab presses (\(savings.keptTabPresses) kept)")
                    .font(.caption)
            }
            Text("Kept after it: \(record.outcome.typedNext?.debugDescription ?? "not yet known")").font(.caption.monospaced())
            if let hiddenBy = record.outcome.hiddenBy {
                // Secondary rather than orange, which sat too close to the rejected parts' red.
                Label("Went away after \(record.outcome.visibleMilliseconds ?? 0) ms: \(hiddenBy)", systemImage: "eye.slash")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// What each color means, with how many of the suggestion's words fell in each.
    private var partsLegend: some View {
        let parts = record.parts
        let count = { (outcome: CompletionRecord.PartOutcome) in parts.filter { $0.outcome == outcome }.count }
        return HStack(spacing: 12) {
            legendItem("Accepted", count: count(.accepted), color: .green,
                       help: "In the text the user kept: taken with Tab or typed the same")
            legendItem("Taken, then removed", count: count(.removed), color: .orange,
                       help: "Taken with Tab or typed through, then deleted or rewritten")
            legendItem("Rejected", count: count(.rejected), color: .red,
                       help: "Never taken: the user went on differently here or before it")
            legendItem("Not known yet", count: count(.unknown), color: .primary,
                       help: "Too little typed after it so far")
        }
        .font(.caption)
    }

    private func legendItem(_ title: String, count: Int, color: Color, help: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text("\(title) \(count)").foregroundStyle(.secondary)
        }
        .help(help)
    }

    private var wholeDecodeSummary: String {
        let tokens = record.output.trace.map { ", \($0.tokens.count) tokens" } ?? ""
        return "whole decode \(record.output.latencyMilliseconds) ms\(tokens)"
    }

    /// Where the time went: the first word, the whole first decode, and each refill after it.
    private var latencyBlock: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if let firstWord = record.output.firstWordMilliseconds {
                    Text("First word \(firstWord) ms").font(.body.monospacedDigit().weight(.semibold))
                } else {
                    Text("First word not recorded").foregroundStyle(.secondary)
                }
                Text(wholeDecodeSummary).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            ForEach(Array((record.outcome.refillParts ?? []).enumerated()), id: \.offset) { index, refill in
                Text("Refill \(index + 1): \(refill.summary)").font(.caption.monospaced())
            }
        }
    }

    private var replayControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            if record.pinyin != nil {
                Text("This card was recorded with the retired pinyin decoder.")
                    .foregroundStyle(.secondary)
            } else {
                HStack {
                    Stepper("Show \(tokenLimit) tokens", value: $tokenLimit, in: SuggestionLength.tokenLimits)
                    Spacer()
                    Stepper("Decode \(maxTokens) tokens", value: $maxTokens, in: 1...64)
                }
                Toggle("Edit the prompt", isOn: $editsPrompt)
                if editsPrompt {
                    TextEditor(text: $editedPrompt)
                        .font(.system(.caption, design: .monospaced))
                        .frame(minHeight: 160)
                        .border(Color.secondary.opacity(0.3))
                }
                // Any installed model: one other than the model in use is loaded for the replay.
                Picker("Model", selection: $replayModel) {
                    ForEach(replayer.installedModels) { model in
                        Text(model.filename == replayer.currentModel ? "\(model.displayName) (in use)" : model.displayName)
                            .tag(model.filename)
                    }
                }
                HStack {
                    Button(isReplaying ? "Running…" : "Replay") { runReplay() }
                        .disabled(isReplaying || replayModel.isEmpty)
                    if let replayError { Text(replayError).foregroundStyle(.red).font(.caption) }
                }
            }
            ForEach(record.replays.reversed()) { replay in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(replay.model.map(RuntimeModelCatalog.displayName(for:)) ?? "model")"
                        + "\(replay.tokenLimit.map { " · \($0) tokens" } ?? "") · \(replay.latencyMilliseconds) ms"
                        + (replay.fillInTheMiddle == true ? " · fill-in-the-middle" : "")
                        + (replay.editedPrompt == nil ? "" : " · edited prompt"))
                        .font(.caption).foregroundStyle(.secondary)
                    Text(replay.shown.isEmpty ? "∅" : replay.shown).font(.system(.body, design: .monospaced))
                    if let trace = replay.trace { TokenFlowView(trace: trace) }
                }
                .padding(6)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
            }
        }
    }

    private func runReplay() {
        isReplaying = true
        replayError = nil
        let request = CompletionReplayer.Request(
            tokenLimit: tokenLimit, maxTokens: maxTokens,
            editedPrompt: editsPrompt && editedPrompt != record.prompt ? editedPrompt : nil,
            model: replayModel
        )
        Task {
            do {
                try await replayer.replay(record.id, with: request)
            } catch {
                replayError = error.localizedDescription
            }
            isReplaying = false
        }
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        section(title, content: content) { EmptyView() }
    }

    private func section(
        _ title: String, @ViewBuilder content: () -> some View, @ViewBuilder accessory: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.subheadline.weight(.semibold))
                Spacer()
                accessory()
            }
            content()
        }
    }
}

/// Generated pieces as chips colored by probability: green when the model was sure, red when not,
/// each with when it was decoded (from the request's start) where that was recorded. The piece the
/// retired certainty stop turned away is shown struck through.
private struct TokenFlowView: View {
    let trace: GenerationTrace

    var body: some View {
        FlowLayout(spacing: 4) {
            ForEach(Array(trace.tokens.enumerated()), id: \.offset) { _, token in
                chip(token, rejected: false)
            }
            if let rejected = trace.rejected { chip(rejected, rejected: true) }
        }
    }

    private func chip(_ token: GenerationTrace.Token, rejected: Bool) -> some View {
        VStack(spacing: 1) {
            Text(token.text.replacingOccurrences(of: " ", with: "␣").replacingOccurrences(of: "\n", with: "⏎"))
                .font(.system(.callout, design: .monospaced))
                .strikethrough(rejected)
            Text("\(Int((token.probability * 100).rounded()))%").font(.caption2.monospacedDigit())
            if let milliseconds = token.milliseconds {
                Text("\(milliseconds) ms").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(
            (rejected ? Color.gray : Color(hue: 0.33 * token.probability, saturation: 0.6, brightness: 0.9)).opacity(0.35),
            in: RoundedRectangle(cornerRadius: 4)
        )
    }
}

/// The prompt as sent, with the typed text and the screen text tinted so their place is visible.
/// A text view rather than `Text`, for the system find bar: ⌘F opens it (`findRequests`), every
/// match is highlighted, and Return and ⇧Return (or ⌘G and ⇧⌘G) step through them.
private struct PromptTextView: NSViewRepresentable {
    let record: CompletionRecord
    let findRequests: Int

    final class Coordinator {
        var recordID: String?
        var findRequests = 0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.drawsBackground = false
        if let textView = scrollView.documentView as? NSTextView {
            textView.isEditable = false
            textView.isSelectable = true
            textView.usesFindBar = true
            textView.isIncrementalSearchingEnabled = true
            textView.drawsBackground = false
            textView.textContainerInset = NSSize(width: 6, height: 6)
        }
        scrollView.wantsLayer = true
        scrollView.layer?.cornerRadius = 6
        scrollView.layer?.backgroundColor = NSColor.secondaryLabelColor.withAlphaComponent(0.06).cgColor
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        if context.coordinator.recordID != record.id {
            context.coordinator.recordID = record.id
            textView.textStorage?.setAttributedString(attributed)
        }
        if context.coordinator.findRequests != findRequests {
            context.coordinator.findRequests = findRequests
            textView.window?.makeFirstResponder(textView)
            let action = NSMenuItem()
            action.tag = NSTextFinder.Action.showFindInterface.rawValue
            textView.performTextFinderAction(action)
        }
    }

    private var attributed: NSAttributedString {
        let shown = record.displayPrompt
        let text = NSMutableAttributedString(string: shown, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular),
            .foregroundColor: NSColor.labelColor
        ])
        let prompt = shown as NSString
        let marks: [(String?, NSColor)] = [
            (record.inputs.screenText, .systemOrange), (record.inputs.typedText, .systemBlue)
        ]
        for case let (piece?, color) in marks where !piece.isEmpty {
            let range = prompt.range(of: String(piece.suffix(2000)), options: .backwards)
            if range.location != NSNotFound {
                text.addAttribute(.backgroundColor, value: color.withAlphaComponent(0.15), range: range)
            }
        }
        return text
    }
}

/// Lays children out left to right, wrapping to new lines.
private struct FlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(proposal: proposal, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (index, origin) in arrange(proposal: proposal, subviews: subviews).origins.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: .unspecified)
        }
    }

    private func arrange(proposal: ProposedViewSize, subviews: Subviews) -> (size: CGSize, origins: [CGPoint]) {
        let width = proposal.width ?? .infinity
        var origins: [CGPoint] = []
        var cursorX: CGFloat = 0, cursorY: CGFloat = 0, lineHeight: CGFloat = 0, maxX: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if cursorX > 0, cursorX + size.width > width {
                cursorX = 0
                cursorY += lineHeight + spacing
                lineHeight = 0
            }
            origins.append(CGPoint(x: cursorX, y: cursorY))
            cursorX += size.width + spacing
            lineHeight = max(lineHeight, size.height)
            maxX = max(maxX, cursorX)
        }
        return (CGSize(width: maxX, height: cursorY + lineHeight), origins)
    }
}
