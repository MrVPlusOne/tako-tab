import Foundation

/// File overview:
/// The part of the ghost the next Tab accepts: one acceptance unit
/// (`SuggestionUnits.next(in:)`) after what the host already holds. The inline
/// ghost underlines it (`GhostTextPanelView`), so it is visible why one Tab takes "report, " and
/// the next "and " (the underline was chosen over a dimmed tail and an accent color, Dec 4).
enum NextTabUnit {
    /// Opacity of the ordinary suggestion’s next-Tab underline.
    static let underlineOpacity = 0.55

    /// The UTF-16 range of `fullText` the next Tab accepts, given how much of it the host already
    /// holds; nil when nothing is left.
    static func range(in fullText: String, consumedUTF16: Int) -> NSRange? {
        let full = fullText as NSString
        guard consumedUTF16 < full.length else { return nil }
        let chunk = SuggestionUnits.next(in: full.substring(from: consumedUTF16))
        let end = chunk.lastIndex(where: { !$0.isWhitespace }).map { chunk.index(after: $0) } ?? chunk.startIndex
        let length = chunk[..<end].utf16.count
        return length > 0 ? NSRange(location: consumedUTF16, length: length) : nil
    }
}
