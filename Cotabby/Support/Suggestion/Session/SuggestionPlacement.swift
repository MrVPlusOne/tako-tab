import Foundation

/// File overview:
/// The one rule for whether text the model wrote for one place in the field still fits where the
/// caret is now, and the record of text the user typed or Cotabby inserted that the host has not
/// published yet.
///
/// Every answer is content-addressed: it follows the text before the caret of the request it came
/// from (its anchor) in one writing session. It fits wherever the field now reads that anchor plus
/// the start of the answer (the user typed into it meanwhile), and what remains of the answer is
/// the suggestion there. While the field has not yet shown keys or an insert the event tap has
/// seen, the answer waits instead of being judged against text the user has already moved past. One
/// rule thus replaces the generation-number check, the speculative bet (a request built ahead of the
/// host's publish), the rebase past typed letters and the "has the host published" test that each
/// had their own, so two quick keys, a double letter or a key typed just after an input method's
/// commit no longer let an older publish stand for the newer text.
nonisolated enum SuggestionPlacement {
    enum Fit: Equatable {
        /// The field reads the anchor plus the first `typed` characters of the text: the rest of the
        /// text is the suggestion at the caret.
        case fits(typed: Int)
        /// The field has not caught up with the text the anchor or the keys in transit expect yet:
        /// wait for the host's publish.
        case pending
        /// The text does not belong at the caret.
        case stale
    }

    /// Where `text`, written after `anchor`, belongs given the field `live` and the text it will
    /// read once the keys and inserts in transit publish (`expected`, nil when nothing is in
    /// transit or it is unknown).
    static func fit(
        _ text: String, anchor: FocusedInputContext, live: FocusedInputContext, expected: String?
    ) -> Fit {
        guard live.sessionIdentity.continues(anchor.sessionIdentity), live.selection.length == 0,
              normalized(live.trailingText) == normalized(anchor.trailingText) else { return .stale }
        let livePreceding = normalized(live.precedingText)
        let anchorPreceding = normalized(anchor.precedingText)
        let expectedPreceding = expected.map(normalized)
        // The host is behind: what it shows is on the way to the anchor and to the keys in transit.
        if livePreceding.count < anchorPreceding.count {
            guard anchorPreceding.hasPrefix(livePreceding),
                  let expectedPreceding, expectedPreceding.hasPrefix(anchorPreceding) else { return .stale }
            return .pending
        }
        guard livePreceding.hasPrefix(anchorPreceding) else { return .stale }
        let typed = String(livePreceding.dropFirst(anchorPreceding.count))
        guard normalized(text).hasPrefix(typed) else { return .stale }
        // Keys the host has not shown yet would move the caret past where the text is judged now.
        if let expectedPreceding, expectedPreceding.count > livePreceding.count, expectedPreceding.hasPrefix(livePreceding) {
            return .pending
        }
        return .fits(typed: typed.count)
    }

    /// Non-breaking spaces read as spaces: Chromium stores a space typed at a line end as U+00A0.
    private static func normalized(_ text: String) -> String {
        SuggestionSessionReconciler.spaceNormalized(text)
    }
}

/// Text the event tap has seen typed, or Cotabby has inserted, after the field's last known text,
/// which the host may not have published yet. Keys reach Cotabby before the host processes them, so
/// for a few milliseconds (much longer in Chromium) the field still reads the text from before; this
/// is what it will read once it catches up. Only direct text is recorded: any other key, or a
/// publish that does not continue the record (smart quotes, an input method, an edit elsewhere),
/// makes it unknown until the next one.
nonisolated struct TextInTransit: Equatable {
    /// The field's text before the caret that the recorded text follows; nil when unknown.
    private(set) var base: String?
    /// What was typed or inserted after `base`, in order.
    private(set) var appended = ""

    /// Records `text` typed or inserted at a caret whose field reads `published` before the caret.
    mutating func note(_ text: String, publishedPrecedingText published: String?) {
        guard !text.isEmpty else { return }
        if base == nil || expected(livePrecedingText: published) == nil {
            base = published
            appended = ""
        }
        guard base != nil else { return }
        appended += text
        // A field that never publishes would grow this without bound; the poll's ceiling gives up on
        // such a host anyway.
        if appended.count > 512 { forget() }
    }

    /// The field's text before the caret once everything recorded publishes, given that it reads
    /// `live` now; nil when `live` is not on the way to it (the record no longer describes the field).
    func expected(livePrecedingText live: String?) -> String? {
        guard let base, let live else { return nil }
        let whole = base + appended
        let normalizedLive = SuggestionSessionReconciler.spaceNormalized(live)
        return SuggestionSessionReconciler.spaceNormalized(whole).hasPrefix(normalizedLive)
            && normalizedLive.count >= base.count ? whole : nil
    }

    /// True while the field reading `live` has not shown everything recorded.
    func isInTransit(livePrecedingText live: String?) -> Bool {
        guard let live, let whole = expected(livePrecedingText: live) else { return false }
        return whole.count > live.count
    }

    /// The field published `live`: what it shows is no longer in transit.
    mutating func observe(livePrecedingText live: String?) {
        guard base != nil else { return }
        if let whole = expected(livePrecedingText: live), let live {
            appended = String(whole.dropFirst(live.count))
            base = live
        } else {
            forget()
        }
    }

    mutating func forget() {
        base = nil
        appended = ""
    }
}
