import Foundation

/// File overview:
/// The one rule for whether text the model wrote for one place in the field still fits where the
/// caret is now, and the record of what keys and inserts the host has not published yet will do to
/// the field's text.
///
/// Every answer is content-addressed: it follows the text before the caret of the request it came
/// from (its anchor) in one writing session. It fits wherever the field now reads that anchor plus
/// the start of the answer (the user typed into it meanwhile), and what remains of the answer is
/// the suggestion there. While the field has not yet shown keys or an insert the event tap has
/// seen, the answer is judged against the text the field will read and waits until it reads it. One
/// rule thus replaces the generation-number check, the speculative bet (a request built ahead of the
/// host's publish), the rebase past typed letters and the "has the host published" test that each
/// had their own, so two quick keys, a double letter or a key typed just after an input method's
/// commit no longer let an older publish stand for the newer text.
nonisolated enum SuggestionPlacement {
    enum Fit: Equatable {
        /// The field reads the anchor plus the first `typed` characters of the text: the rest of the
        /// text is the suggestion at the caret.
        case fits(typed: Int)
        /// The text fits what the field will read once what is in transit publishes, or what that is
        /// cannot be told yet: wait for the host's publish.
        case pending
        /// The text does not belong at the caret.
        case stale
    }

    /// Where `text`, written after `anchor`, belongs given the field `live` and what is in transit
    /// to it (`TextInTransit.target`).
    static func fit(
        _ text: String, anchor: FocusedInputContext, live: FocusedInputContext, inTransit target: TextInTransit.Target
    ) -> Fit {
        guard live.sessionIdentity.continues(anchor.sessionIdentity), live.selection.length == 0,
              normalized(live.trailingText) == normalized(anchor.trailingText) else { return .stale }
        switch target {
        case .published:
            return place(text, after: anchor, at: live.precedingText)
        case let .reads(expected):
            // Judged where the caret will be: an older publish never stands for the newer text.
            guard case .fits = place(text, after: anchor, at: expected) else { return .stale }
            return .pending
        case .unknown:
            return .pending
        }
    }

    /// Whether the field reading `preceding` before the caret reads `anchor` plus the start of `text`.
    private static func place(_ text: String, after anchor: FocusedInputContext, at preceding: String) -> Fit {
        let preceding = normalized(preceding)
        let anchorPreceding = normalized(anchor.precedingText)
        guard preceding.hasPrefix(anchorPreceding) else { return .stale }
        let typed = preceding.dropFirst(anchorPreceding.count)
        return normalized(text).hasPrefix(typed) ? .fits(typed: typed.count) : .stale
    }

    /// Non-breaking spaces read as spaces: Chromium stores a space typed at a line end as U+00A0.
    static func normalized(_ text: String) -> String {
        SuggestionSessionReconciler.spaceNormalized(text)
    }
}

/// What the keys the event tap has seen, and the text Cotabby has inserted, will do to the field's
/// text before the caret once the host publishes them. Keys reach Cotabby before the host processes
/// them, so for a few milliseconds (much longer in Chromium) the field still reads the text from
/// before; an earlier key's publish must not pass for a later key's text.
///
/// Typed text and a plain Backspace say exactly what the field will read, so the record keeps the
/// texts it passes through on the way. Any other edit (a move, a paste, Return, an input method's
/// candidate) leaves the result unknown: the record then waits until the field reads something it
/// did not read before that edit, and replays the keys queued after it from there. Only a publish
/// off the record (smart quotes, an edit elsewhere) or a focus change forgets it; forgetting never
/// makes a key look published while it is still in transit, which let an older publish stand for the
/// newer text. A host that skips texts on the way (it shows only the last of several quick keys) is
/// waited for no longer than the coordinator gives any publish.
nonisolated struct TextInTransit: Equatable {
    /// What a decision about the live field should assume about the text the field will read.
    enum Target: Equatable {
        /// Nothing known in transit: the field reads what it will.
        case published
        /// The field will read this text before the caret once everything in transit publishes.
        case reads(String)
        /// An edit whose result cannot be told has not published yet.
        case unknown
    }

    /// A key's effect on the text before the caret.
    enum Edit: Equatable {
        case insert(String)
        case deleteOne
        /// An edit whose result the key does not tell.
        case unknown
        /// Return: its result is unknown too (a new line, a sent and emptied field, or nothing), and
        /// the suggestion on screen stays through it, so the coordinator asks whether one is pending
        /// (`awaitsReturn`).
        case returnKey

        var isUnknown: Bool { self == .unknown || self == .returnKey }
    }

    /// The texts before the caret the field reads in turn as it catches up, from the last one it
    /// published to the one it reads once everything known publishes. Empty when nothing is known.
    private(set) var path: [String] = []
    /// Edits made after an edit with an unknown result, starting with it, in order: they apply once
    /// the field shows that edit. Empty when every edit in transit is known.
    private(set) var queued: [Edit] = []

    /// Records `edit`, made at a caret whose field reads `published` before the caret.
    mutating func note(_ edit: Edit, publishedPrecedingText published: String?) {
        if edit == .insert("") { return }
        if !queued.isEmpty {
            queued.append(edit)
        } else {
            // Start from `published` unless it is on the way the record already describes (an
            // older snapshot read again says nothing new).
            guard let published else { return forget() }
            if path.isEmpty || Self.position(of: published, in: path) == nil { path = [published] }
            if edit.isUnknown {
                queued = [edit]
            } else if let last = path.last, let next = Self.apply(edit, to: last) {
                path.append(next)
            } else {
                return forget()
            }
        }
        // A field that never publishes would grow this without bound; the poll's ceiling gives up on
        // such a host anyway.
        if path.count + queued.count > 256 { forget() }
    }

    /// What the field reading `live` will read once everything recorded publishes.
    func target(livePrecedingText live: String?) -> Target {
        var caughtUp = self
        caughtUp.observe(livePrecedingText: live)
        if !caughtUp.queued.isEmpty { return .unknown }
        // Caught up only when nothing is left after the text the field reads: the same text can
        // recur on the way (a space typed and deleted), and its first appearance is not the last.
        guard caughtUp.path.count > 1, let last = caughtUp.path.last else { return .published }
        return .reads(last)
    }

    /// True while a Return recorded here has not shown in the field reading `live` (and is not
    /// forgotten).
    func awaitsReturn(livePrecedingText live: String?) -> Bool {
        var caughtUp = self
        caughtUp.observe(livePrecedingText: live)
        return caughtUp.awaitsReturn
    }

    /// True while a Return recorded here has not shown in the last text observed.
    var awaitsReturn: Bool { queued.contains(.returnKey) }

    /// True while the field reading `live` has not shown everything recorded.
    func isInTransit(livePrecedingText live: String?) -> Bool {
        target(livePrecedingText: live) != .published
    }

    /// The field published `live`: what it shows is no longer in transit.
    mutating func observe(livePrecedingText live: String?) {
        guard let live else { return forget() }
        guard !path.isEmpty else { return }
        if let index = Self.position(of: live, in: path) {
            path = [live] + path.dropFirst(index + 1)
            return
        }
        // Off the way to the first edit with an unknown result: the field shows that edit.
        guard queued.first?.isUnknown == true else { return forget() }
        queued.removeFirst()
        path = [live]
        let known = queued.prefix { !$0.isUnknown }
        queued.removeFirst(known.count)
        // How many of the keys after the edit the publish already shows cannot be told for sure:
        // assume as many as its text ends with, so nothing waits for keys already shown.
        let shown = (0...known.count).reversed().first { live.hasSuffix(Self.appended(by: known.prefix($0))) } ?? 0
        for edit in known.dropFirst(shown) {
            guard let last = path.last, let next = Self.apply(edit, to: last) else { return forget() }
            path.append(next)
        }
    }

    mutating func forget() {
        path = []
        queued = []
    }

    private static func apply(_ edit: Edit, to text: String) -> String? {
        switch edit {
        case let .insert(inserted): return text + inserted
        case .deleteOne: return text.isEmpty ? nil : String(text.dropLast())
        case .unknown, .returnKey: return nil
        }
    }

    /// The text `edits` leave at the end of whatever they follow (deletions of text before them
    /// cannot be told apart from it, so only what they add is compared).
    private static func appended(by edits: ArraySlice<Edit>) -> String {
        edits.reduce(into: "") { text, edit in
            if case let .insert(inserted) = edit { text += inserted } else if !text.isEmpty { text.removeLast() }
        }
    }

    /// The earliest place on `path` where a field reading `live` can be: one of its texts, or part
    /// of the way through text appended after one. The earliest, because the same text can recur
    /// (typed, then deleted) and a re-read of the old text must not pass for the later one.
    private static func position(of live: String, in path: [String]) -> Int? {
        let live = SuggestionPlacement.normalized(live)
        let texts = path.map(SuggestionPlacement.normalized)
        return texts.indices.first { index in
            if texts[index] == live { return true }
            guard index + 1 < texts.count else { return false }
            let next = texts[index + 1]
            return live.hasPrefix(texts[index]) && next.hasPrefix(live) && live.count < next.count
        }
    }
}
