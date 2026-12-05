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
/// did not read before that edit. Only a publish off the record (smart quotes, an edit elsewhere) or
/// a focus change forgets it; forgetting never makes a key look published while it is still in
/// transit, which let an older publish stand for the newer text.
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

    /// An edit whose result the key does not tell, not yet shown by the field.
    struct UnknownEdit: Equatable {
        /// The texts the field reads on its way to the edit (`path` when it was made).
        var before: [String]
        /// Keys typed after it, or nil when one of them was another edit that cannot be replayed.
        var typedAfter: String?
    }

    /// The texts before the caret the field reads in turn as it catches up, from the last one it
    /// published to the one it reads once everything recorded publishes. Empty when nothing is known.
    private(set) var path: [String] = []
    private(set) var unknownEdit: UnknownEdit?

    /// Records `text` typed or inserted at a caret whose field reads `published` before the caret.
    mutating func note(_ text: String, publishedPrecedingText published: String?) {
        guard !text.isEmpty else { return }
        if unknownEdit != nil {
            unknownEdit?.typedAfter?.append(contentsOf: text)
            return
        }
        extend(from: published) { $0 + text }
    }

    /// Records a Backspace with nothing selected: one character before the caret goes.
    mutating func noteDeletion(publishedPrecedingText published: String?) {
        if unknownEdit != nil {
            unknownEdit?.typedAfter = nil
            return
        }
        extend(from: published) { $0.isEmpty ? nil : String($0.dropLast()) }
    }

    /// Records an edit whose effect on the text before the caret the key does not tell.
    mutating func noteUnknownEdit(publishedPrecedingText published: String?) {
        if unknownEdit != nil {
            unknownEdit?.typedAfter = nil
            return
        }
        rebase(on: published)
        guard !path.isEmpty else { return }
        unknownEdit = UnknownEdit(before: path, typedAfter: "")
        path = []
    }

    /// What the field reading `live` will read once everything recorded publishes.
    func target(livePrecedingText live: String?) -> Target {
        var caughtUp = self
        caughtUp.observe(livePrecedingText: live)
        if caughtUp.unknownEdit != nil { return .unknown }
        guard let last = caughtUp.path.last, let live,
              SuggestionPlacement.normalized(last) != SuggestionPlacement.normalized(live) else { return .published }
        return .reads(last)
    }

    /// True while the field reading `live` has not shown everything recorded.
    func isInTransit(livePrecedingText live: String?) -> Bool {
        target(livePrecedingText: live) != .published
    }

    /// The field published `live`: what it shows is no longer in transit.
    mutating func observe(livePrecedingText live: String?) {
        guard let live else { return forget() }
        if let edit = unknownEdit {
            // Still on the way to the edit (a poll re-reading the old text, an earlier key's publish).
            if Self.position(of: live, in: edit.before) != nil { return }
            unknownEdit = nil
            path = [live]
            // The publish shows the edit. How many keys typed after it it already shows cannot be
            // told for sure: assume as many as its text ends with, so nothing waits for keys shown.
            guard let typed = edit.typedAfter else { return }
            let shown = (0...typed.count).reversed().first { live.hasSuffix(String(typed.prefix($0))) } ?? 0
            if shown < typed.count { path.append(live + String(typed.dropFirst(shown))) }
            return
        }
        guard !path.isEmpty else { return }
        guard let index = Self.position(of: live, in: path) else { return forget() }
        path = [live] + path.dropFirst(index + 1)
    }

    mutating func forget() {
        path = []
        unknownEdit = nil
    }

    /// Starts from `published` unless it is on the way the record already describes (an older
    /// snapshot read again says nothing new).
    private mutating func rebase(on published: String?) {
        guard let published else { return forget() }
        if path.isEmpty || Self.position(of: published, in: path) == nil { path = [published] }
    }

    private mutating func extend(from published: String?, by edit: (String) -> String?) {
        rebase(on: published)
        guard let last = path.last, let next = edit(last) else { return forget() }
        path.append(next)
        // A field that never publishes would grow this without bound; the poll's ceiling gives up on
        // such a host anyway.
        if path.count > 256 { forget() }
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
