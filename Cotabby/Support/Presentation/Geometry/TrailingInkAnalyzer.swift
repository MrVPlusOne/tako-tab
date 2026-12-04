import Foundation

/// File overview:
/// Decides from a capture of the caret's line to the right of the caret whether the host paints
/// anything there.
///
/// Why this exists: a web editor can draw content after the caret that Accessibility never
/// reports. Slack's composer shows an emoji as an image that is in neither the field's text nor its
/// element tree (read 2026-12-04: the value "you can test here" with the caret at 17 of 17 while an
/// emoji sat right of the caret), so the caret reads as the end of its line and an inline ghost was
/// drawn over the emoji. The pixels are the one place that content shows.
///
/// Rule: the background is the median color of the strip; a pixel is content when its color stands
/// `contentDistance` off it. Unlike the text analyzers, saturated pixels count (an emoji is mostly
/// color). Content needs `minimumContentPixels` pixels and at least `minimumContentColumns` columns
/// holding two or more of them, so a stray antialiased pixel, or the host's caret bar at the strip's
/// left edge, is not content. Pure (bitmap in, verdict out) so the rule is unit-tested on drawn strips.
enum TrailingInkAnalyzer {
    static let contentDistance = 0.25
    static let minimumContentPixels = 12
    static let minimumContentColumns = 3

    /// True when the strip holds painted content. `ignoredColumns` (bitmap columns) are left out,
    /// for parts of the strip covered by Cotabby's own panel, which the capture returns black.
    static func hasContent(_ bitmap: RGBABitmap, ignoredColumns: Range<Int>? = nil) -> Bool {
        guard bitmap.width > 0, bitmap.height > 0 else { return false }
        var reds: [Double] = []
        var greens: [Double] = []
        var blues: [Double] = []
        let included = (0..<bitmap.width).filter { !(ignoredColumns?.contains($0) ?? false) }
        guard !included.isEmpty else { return false }
        for row in 0..<bitmap.height {
            for column in included {
                let pixel = bitmap.pixel(column: column, row: row)
                reds.append(pixel.red)
                greens.append(pixel.green)
                blues.append(pixel.blue)
            }
        }
        let background = (median(reds), median(greens), median(blues))
        var count = 0
        var perColumn: [Int: Int] = [:]
        for row in 0..<bitmap.height {
            for column in included {
                let pixel = bitmap.pixel(column: column, row: row)
                let distance = ((pixel.red - background.0) * (pixel.red - background.0)
                    + (pixel.green - background.1) * (pixel.green - background.1)
                    + (pixel.blue - background.2) * (pixel.blue - background.2)).squareRoot()
                guard distance > contentDistance else { continue }
                count += 1
                perColumn[column, default: 0] += 1
            }
        }
        return count >= minimumContentPixels && perColumn.values.filter { $0 >= 2 }.count >= minimumContentColumns
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }
}
