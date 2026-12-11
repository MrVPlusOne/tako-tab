import Foundation

/// File overview:
/// The part of the ghost the next Tab accepts: one acceptance unit
/// (`SuggestionUnits.next(in:)`) after what the host already holds. The inline
/// ghost underlines it (`GhostTextPanelView`), so it is visible why one Tab takes "report, " and
/// the next "and " (the underline was chosen over a dimmed tail and an accent color, Dec 4).
enum NextTabUnit {
    /// Both suggestion cards use a solid line at this fraction of their suggestion text color.
    static let underlineOpacity = 0.55

    /// The UTF-16 range of `fullText` the next Tab accepts, given how much of it the host already
    /// holds; nil when nothing is left.
    static func range(in fullText: String, consumedUTF16: Int) -> NSRange? {
        let full = fullText as NSString
        guard consumedUTF16 < full.length else { return nil }
        return underlineRange(of: SuggestionUnits.next(in: full.substring(from: consumedUTF16)), offset: consumedUTF16)
    }

    /// The ending spaces are inserted but not underlined; a line under blank space looks stray.
    /// The pinyin card supplies the entire key-covering chunk, which may span several units.
    static func underlineRange(of chunk: String, offset: Int = 0) -> NSRange? {
        let end = chunk.lastIndex(where: { !$0.isWhitespace }).map { chunk.index(after: $0) } ?? chunk.startIndex
        let length = chunk[..<end].utf16.count
        return length > 0 ? NSRange(location: offset, length: length) : nil
    }
}
