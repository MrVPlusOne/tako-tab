import CoreGraphics
import Foundation
import ImageIO
import Logging
import UniformTypeIdentifiers

/// File overview:
/// Converts the focused input's window or surrounding crop into OCR text for prompt injection.
/// The pipeline is: focused snapshot -> screenshot -> Apple OCR -> cleanup/selection -> bounded
/// visible-context excerpt.
///
/// Keeping capture and OCR cleanup at this boundary gives the suggestion coordinator a small
/// plain-text value instead of exposing raw screenshots or OCR implementation details.

enum ScreenshotContextGenerationError: LocalizedError {
    /// Screen Recording permission is missing. Kept apart from `unavailable` so the coordinator
    /// can park the session and restart it on a grant without matching on the message text.
    case permissionMissing(String)
    case unavailable(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .permissionMissing(let message), .unavailable(let message), .failed(let message):
            return message
        }
    }
}

/// Async seam for field-scoped refresh tests; implementations own capture/OCR, not scheduling.
@MainActor
protocol ScreenshotContextGenerating {
    func generateContext(
        for context: FocusedInputSnapshot,
        configuration: VisualContextConfiguration,
        onStatusChange: (@MainActor @Sendable (VisualContextStatus) -> Void)?
    ) async throws -> VisualContextExcerpt
}

@MainActor
final class ScreenshotContextGenerator: ScreenshotContextGenerating {
    /// Capture succeeded but nothing usable was readable; the session reports this as unavailable
    /// rather than failed because a later refresh of the same field may well find text.
    private static let noVisibleTextError = ScreenshotContextGenerationError.unavailable(
        "The screenshot did not contain enough visible text to build prompt context."
    )

    private let screenshotService: any WindowScreenshotCapturing
    /// Nil in production: each pass then builds a `ScreenTextExtractor` sized by that pass's
    /// configuration. Tests inject a fixed extractor.
    private let textExtractor: (any ScreenTextExtracting)?

    /// Recent OCR extractions keyed by a pixel hash of the captured crop outside the focused field,
    /// so refocusing a window whose content has not changed, or typing into a field while the rest
    /// of the window stays put, skips the Vision pass (the dominant cost of this pipeline).
    /// Only the raw extraction is cached: hygiene and bounding still rerun against the live field
    /// text below, so a cache hit stays byte-identical to re-OCRing identical pixels. Bounded to a
    /// few entries so alt-tabbing between two or three windows keeps hitting.
    private var extractionCache: [CachedExtraction] = []

    /// One bounded cache entry couples pixels and capture policy to their OCR result.
    /// The generator owns it until eviction; live-field hygiene is never cached here.
    private struct CachedExtraction {
        let hash: UInt64
        let configuration: VisualContextConfiguration
        let extracted: ExtractedScreenText
    }
    private static let extractionCacheLimit = 4

    init(
        screenshotService: any WindowScreenshotCapturing = WindowScreenshotService(),
        textExtractor: (any ScreenTextExtracting)? = nil
    ) {
        self.screenshotService = screenshotService
        self.textExtractor = textExtractor
    }

    /// Captures according to the selected engine's privacy profile and returns bounded text. The
    /// profile arrives with each call instead of living on the generator, so the engine that asked
    /// for this pass alone decides how much of the screen it may read.
    func generateContext(
        for context: FocusedInputSnapshot,
        configuration: VisualContextConfiguration,
        onStatusChange: (@MainActor @Sendable (VisualContextStatus) -> Void)? = nil
    ) async throws -> VisualContextExcerpt {
        let screenshot = try await captureScreenshot(for: context, configuration: configuration, onStatusChange: onStatusChange)
        try Task.checkCancellation()

        onStatusChange?(.extractingText)

        let fieldPixels = screenshot.fieldRegion?.pixelRect(width: screenshot.image.width, height: screenshot.image.height)
        let pixelHash = await Task.detached(priority: .utility) {
            Self.pixelHash(of: screenshot.image, excluding: fieldPixels)
        }.value
        try Task.checkCancellation()
        if let pixelHash, let cached = cachedExtraction(for: pixelHash, configuration: configuration) {
            return try await finishedExcerpt(
                from: cached, context: context, screenshot: screenshot, configuration: configuration, reusedExtraction: true
            )
        }

        let extracted: ExtractedScreenText
        do {
            let extractor = textExtractor ?? ScreenTextExtractor(
                maxImageDimension: configuration.maxImageDimension,
                maxRecognizedCharacters: configuration.maxRecognizedCharacters
            )
            extracted = try await extractor.extractText(from: screenshot.image)
            try Task.checkCancellation()
        } catch ScreenTextExtractionError.noRecognizedText {
            guard let windowTitle = screenshot.windowTitle else {
                throw Self.noVisibleTextError
            }

            let finalTitleContext = String(
                windowTitle.trimmingCharacters(in: .whitespacesAndNewlines).prefix(configuration.maxSummaryCharacters)
            )
            guard hasMeaningfulSignal(finalTitleContext, configuration: configuration) else {
                throw Self.noVisibleTextError
            }

            CotabbyLogger.app.debug("Visual context ready source=window_title chars=\(finalTitleContext.count)")
            return VisualContextExcerpt(text: finalTitleContext)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ScreenTextExtractionError {
            throw ScreenshotContextGenerationError.unavailable(error.localizedDescription)
        } catch {
            throw ScreenshotContextGenerationError.failed(error.localizedDescription)
        }

        storeExtraction(extracted, for: pixelHash, configuration: configuration)
        return try await finishedExcerpt(
            from: extracted, context: context, screenshot: screenshot, configuration: configuration, reusedExtraction: false
        )
    }

    /// Hygiene, normalization, bounding, and the meaningful-signal gate, shared by the fresh and
    /// cache-hit paths so a hit stays byte-identical to re-OCRing the same pixels. The field-text
    /// stripping in particular must rerun per call: the cached extraction may have been taken when
    /// the user's own typed text differed.
    private func finishedExcerpt(
        from extracted: ExtractedScreenText,
        context: FocusedInputSnapshot,
        screenshot: CapturedWindowScreenshot,
        configuration: VisualContextConfiguration,
        reusedExtraction: Bool
    ) async throws -> VisualContextExcerpt {
        // On a cache hit the stale typed text sits inside the field's region and is dropped the
        // same way as on a fresh read (see `screenText`).
        let droppedFieldLineCount = extracted.lines.count
            - (screenshot.fieldRegion?.excluding(extracted.lines) ?? extracted.lines).count
        let geometry = CompletionRecord.ScreenGeometry(
            focusBounds: screenshot.focusBounds,
            composerBounds: screenshot.composerBounds,
            fieldBounds: screenshot.fieldRegion?.bounds
        )
        let finalContextText = await Task.detached(priority: .utility) {
            Self.screenText(
                lines: extracted.lines,
                fieldText: context.precedingText + " " + context.trailingText,
                geometry: geometry,
                configuration: configuration
            )
        }.value
        try Task.checkCancellation()

        if CotabbyDebugOptions.isEnabled {
            saveDebugScreenshot(
                screenshot.image,
                text: extracted.text,
                name: sanitizedDebugName(from: context.applicationName)
            )
        }

        guard hasMeaningfulSignal(finalContextText, configuration: configuration) else {
            throw Self.noVisibleTextError
        }
        if CotabbyDebugOptions.isRecording() {
            ScreenCaptureMemory.shared.remember(.init(
                fieldKey: CompletionLogRecorder.fieldKey(context.elementIdentifier, context.focusChangeSequence),
                screenText: finalContextText,
                image: screenshot.image,
                geometry: geometry
            ))
        }

        CotabbyLogger.app.debug(
            "Visual context ready source=ocr chars=\(finalContextText.count)",
            metadata: [
                "ocr": .string(reusedExtraction ? "cached" : "fresh"),
                "field_lines_dropped": .stringConvertible(droppedFieldLineCount)
            ]
        )

        return VisualContextExcerpt(text: finalContextText)
    }

    /// The prompt's screen text from one capture's OCR lines. The focused field's own lines go
    /// first, by position: its text is already the caret prefix, and the screenshot usually shows a
    /// keystroke or two more than the snapshot it is compared with, so the text-based echo strip
    /// misses exactly the line being typed (in a long document the region is only the caret's line,
    /// see `FocusedFieldScreenRegion`). Then garbled lines and lines echoing the field are dropped
    /// and the text nearest the field is kept within the budget. The lines that remain reach the
    /// prompt as OCR read them: no characters are replaced. No model summarization: a base model
    /// conditions fine on raw context. Pure, so stored captures can be replayed through it
    /// (`ScreenTextReplayTests`).
    nonisolated static func screenText(
        lines allLines: [OCRTextHygiene.OCRLine],
        fieldText: String,
        geometry: CompletionRecord.ScreenGeometry,
        configuration: VisualContextConfiguration
    ) -> String {
        let fieldRegion = geometry.fieldBounds.flatMap(FocusedFieldScreenRegion.init(bounds:))
        let lines = fieldRegion?.excluding(allLines) ?? allLines
        guard configuration.capturesEntireWindow else {
            // The narrow capture reads top down; its budget keeps the start.
            let cleaned = OCRTextHygiene.clean(lines: lines, fieldText: fieldText, maxChars: configuration.maxRecognizedCharacters)
            return String(cleaned.prefix(configuration.maxSummaryCharacters)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Already within the budget, nearest the field last.
        return VisualContextExcerptSelector.select(
            lines: lines, fieldText: fieldText, focusBounds: geometry.focusBounds,
            composerBounds: geometry.composerBounds, maxCharacters: configuration.maxSummaryCharacters
        )
    }

    // MARK: - Extraction cache

    /// FNV-1a over a strided sample of the image bytes, mixed with the dimensions. Sampling every
    /// 17th byte keeps the hash sub-millisecond on Retina crops while still touching every row;
    /// any real content change moves enough antialiased pixels that a stride collision is
    /// vanishingly unlikely, and the worst case of one is reusing OCR text for a window whose
    /// pixels barely changed. `nil` (no readable backing data) simply disables caching.
    ///
    /// `excluded` is the focused field (see `FocusedFieldScreenRegion`): its pixels change with
    /// every keystroke while its text never reaches the excerpt, so skipping them lets a recapture
    /// whose only change is the user's typing hit the cache. The rectangle itself is mixed in, so
    /// the cached lines are always judged against the same field geometry they were recognized with.
    nonisolated private static func pixelHash(
        of image: CGImage,
        excluding excluded: FocusedFieldScreenRegion.PixelRect?
    ) -> UInt64? {
        guard let data = image.dataProvider?.data,
              let bytes = CFDataGetBytePtr(data) else {
            return nil
        }

        let length = CFDataGetLength(data)
        let bytesPerRow = image.bytesPerRow
        let bytesPerPixel = max(image.bitsPerPixel / 8, 1)
        let prime: UInt64 = 0x0000_0100_0000_01B3
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        var index = 0
        // 17, not 16: with 4-byte pixels a multiple-of-4 stride lands on the same color channel
        // forever, so a chroma-only change (e.g. a theme toggle with unchanged luminance) could
        // hash identically. A stride coprime with the pixel size cycles through all four channels.
        while index < length {
            if let excluded, bytesPerRow > 0,
               excluded.rows.contains(index / bytesPerRow),
               excluded.columns.contains((index % bytesPerRow) / bytesPerPixel) {
                index += 17
                continue
            }
            hash = (hash ^ UInt64(bytes[index])) &* prime
            index += 17
        }
        hash = (hash ^ UInt64(image.width)) &* prime
        hash = (hash ^ UInt64(image.height)) &* prime
        if let excluded {
            for edge in [excluded.rows.lowerBound, excluded.rows.upperBound,
                         excluded.columns.lowerBound, excluded.columns.upperBound] {
                hash = (hash ^ UInt64(edge)) &* prime
            }
        }
        return hash
    }

    private func cachedExtraction(for hash: UInt64, configuration: VisualContextConfiguration) -> ExtractedScreenText? {
        extractionCache.first(where: { $0.hash == hash && $0.configuration == configuration })?.extracted
    }

    private func storeExtraction(_ extracted: ExtractedScreenText, for hash: UInt64?, configuration: VisualContextConfiguration) {
        guard let hash else {
            return
        }

        extractionCache.removeAll { $0.hash == hash }
        extractionCache.append(CachedExtraction(hash: hash, configuration: configuration, extracted: extracted))
        if extractionCache.count > Self.extractionCacheLimit {
            extractionCache.removeFirst(extractionCache.count - Self.extractionCacheLimit)
        }
    }

    private func captureScreenshot(
        for context: FocusedInputSnapshot,
        configuration: VisualContextConfiguration,
        onStatusChange: (@MainActor @Sendable (VisualContextStatus) -> Void)?
    ) async throws -> CapturedWindowScreenshot {
        onStatusChange?(.capturing)
        do {
            return try await screenshotService.captureSnapshot(
                around: context,
                snapshotDimension: configuration.snapshotDimension,
                capturesEntireWindow: configuration.capturesEntireWindow
            )
        } catch WindowScreenshotError.screenRecordingPermissionMissing {
            throw ScreenshotContextGenerationError.permissionMissing(
                WindowScreenshotError.screenRecordingPermissionMissing.localizedDescription
            )
        } catch let error as WindowScreenshotError {
            throw ScreenshotContextGenerationError.unavailable(error.localizedDescription)
        } catch {
            throw ScreenshotContextGenerationError.failed(error.localizedDescription)
        }
    }

    /// We reject OCR text that is mostly punctuation or numeric noise because that would hurt
    /// the completion prompt more than help it.
    private func hasMeaningfulSignal(_ text: String, configuration: VisualContextConfiguration) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= configuration.minRecognizedCharacterCount else {
            return false
        }

        let letterCount = trimmed.unicodeScalars.filter(CharacterSet.letters.contains).count
        return letterCount >= 4
    }

    /// Maximum number of debug capture pairs (png + txt) kept per application folder.
    private static let maxDebugCapturesPerApp = 20

    private func saveDebugScreenshot(_ image: CGImage, text: String, name: String) {
        guard let logsURL = CotabbyDebugOptions.logsDirectory else {
            return
        }

        let appFolderURL = logsURL
            .appendingPathComponent("screenshots")
            .appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: appFolderURL, withIntermediateDirectories: true)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MMM d, yyyy 'at' h.mm.ss.SSS a"
        let timestamp = formatter.string(from: Date())

        let fileURL = appFolderURL.appendingPathComponent("\(timestamp).png")
        let textURL = appFolderURL.appendingPathComponent("\(timestamp).txt")

        if let dest = CGImageDestinationCreateWithURL(
            fileURL as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) {
            CGImageDestinationAddImage(dest, image, nil)
            if CGImageDestinationFinalize(dest) {
                try? text.write(to: textURL, atomically: true, encoding: .utf8)
                evictOldDebugCaptures(in: appFolderURL)
            }
        }
    }

    /// Keeps only the newest `maxDebugCapturesPerApp` png+txt pairs per app folder,
    /// deleting the oldest files first (by creation date).
    private func evictOldDebugCaptures(in folderURL: URL) {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: [.creationDateKey],
            options: .skipsHiddenFiles
        ) else {
            return
        }

        let pngFiles = contents
            .filter { $0.pathExtension == "png" }
            .sorted { lhs, rhs in
                let lhsDate = (try? lhs.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
                let rhsDate = (try? rhs.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
                return lhsDate < rhsDate
            }

        let overflow = pngFiles.count - Self.maxDebugCapturesPerApp
        guard overflow > 0 else { return }

        for pngURL in pngFiles.prefix(overflow) {
            let txtURL = pngURL.deletingPathExtension().appendingPathExtension("txt")
            try? fm.removeItem(at: pngURL)
            try? fm.removeItem(at: txtURL)
        }
    }

    private func sanitizedDebugName(from rawName: String) -> String {
        let allowedCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let replacement = UnicodeScalar("_")
        let sanitizedScalars = rawName.unicodeScalars.map { scalar in
            allowedCharacters.contains(scalar) ? scalar : replacement
        }
        let sanitizedName = String(String.UnicodeScalarView(sanitizedScalars))
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return sanitizedName.isEmpty ? "unknown-app" : sanitizedName
    }
}
