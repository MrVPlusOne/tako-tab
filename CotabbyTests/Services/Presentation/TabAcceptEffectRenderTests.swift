import AppKit
import ImageIO
import QuartzCore
import UniformTypeIdentifiers
import XCTest
@testable import Cotabby

/// Animated pictures of the Tab-accept sparks, to judge them without running the app: a text field
/// with a ghost suggestion drawn by the real `GhostTextPanelView`, five Tabs taking its words one at
/// a time, and each burst played by the real `TabAcceptEffectController` layers, frame by frame from
/// Core Animation's presentation of them. Opt-in: `TEST_RUNNER_COTABBY_TAB_EFFECT_OUT=<folder>`
/// writes `tab-sparks-light.gif` and `tab-sparks-dark.gif`, each in the look the overlay plays in
/// that appearance. Run with `-only-testing:CotabbyTests/TabAcceptEffectRenderTests`.
@MainActor
final class TabAcceptEffectRenderTests: XCTestCase {
    private static let typed = "Not the data mix, the grad norm"
    private static let suggestion = " blew up immediately after warmup"
    /// When each Tab lands, in seconds; the words get longer and shorter so the burst's growth shows.
    private static let tabTimes: [TimeInterval] = [0.7, 1.35, 1.95, 2.75, 3.4]
    private static let duration: TimeInterval = 4.6
    private static let framesPerSecond = 30.0
    private static let scale: CGFloat = 2
    private static let rowSize = CGSize(width: 640, height: 118)
    private static let labelWidth: CGFloat = 96

    func test_renderSparksInLightAndDark() throws {
        guard let out = ProcessInfo.processInfo.environment["COTABBY_TAB_EFFECT_OUT"] else {
            throw XCTSkip("Set TEST_RUNNER_COTABBY_TAB_EFFECT_OUT")
        }
        let folder = URL(fileURLWithPath: out)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Light fields get crisp vermilion: on a light page Takode's glowing embers read as pale
        // smudges (compared here on Dec 5). Dark fields get the embers.
        try writeGIF(renderRow(label: "Light", look: .vermilion, dark: false), to: folder.appendingPathComponent("tab-sparks-light.gif"))
        try writeGIF(renderRow(label: "Dark", look: .ember, dark: true), to: folder.appendingPathComponent("tab-sparks-dark.gif"))
    }

    // MARK: - One row: a field, its ghost and one style's bursts

    private func renderRow(label: String, look: TabAcceptEffect.Look, dark: Bool) throws -> [CGImage] {
        let font = NSFont.systemFont(ofSize: 15)
        let field = CGRect(x: Self.labelWidth, y: 14, width: Self.rowSize.width - Self.labelWidth - 16, height: 54)
        let textLeft = field.minX + 14
        let baseline = field.midY - (font.ascender + font.descender) / 2
        let caretHeight = font.ascender - font.descender + 2
        let caretTop = baseline + font.ascender + 1
        let typedWidth = width(of: Self.typed, font: font)

        func layout(consumed: Int) -> GhostTextLayout? {
            GhostTextLayout.make(GhostTextLayout.Input(
                fullText: Self.suggestion,
                consumedUTF16: consumed,
                font: font,
                anchorTopLeft: CGPoint(x: textLeft + typedWidth, y: caretTop),
                boxHeight: caretHeight,
                baselineOffsetFromTop: caretTop - baseline,
                allowsMultipleRows: false,
                keycapWidth: GhostTextPanelView.keycapWidth(for: "tab")
            ))
        }

        // Each Tab takes the next unit, exactly as the ghost underlines it; its burst plays over the
        // word's letters as they were drawn just before the accept.
        var consumedAfter: [Int] = []
        let canvas = try effectCanvas()
        var consumed = 0
        for (index, time) in Self.tabTimes.enumerated() {
            let unit = try XCTUnwrap(NextTabUnit.range(in: Self.suggestion, consumedUTF16: consumed))
            let box = try XCTUnwrap(layout(consumed: consumed)?.glyphBox(of: unit))
            let word = (Self.suggestion as NSString).substring(with: unit).trimmingCharacters(in: .whitespaces)
            let particles = TabAcceptEffect.particles(wordBox: box, wordLength: word.count, look: look, seed: UInt64(index + 1))
            TabAcceptEffectController.layers(for: particles, beginTime: time).forEach(canvas.addSublayer)
            consumed = NSMaxRange(unit)
            consumedAfter.append(consumed)
        }

        let ghostView = GhostTextPanelView(frame: CGRect(origin: .zero, size: Self.rowSize))
        let frameCount = Int(Self.duration * Self.framesPerSecond)
        return try (0..<frameCount).map { frame in
            let time = Double(frame) / Self.framesPerSecond
            let taken = Array(zip(Self.tabTimes, consumedAfter)).last { $0.0 <= time }?.1 ?? 0
            return try drawFrame { context in
                drawField(field, in: context, dark: dark)
                drawLabel(label, in: context, dark: dark)
                let host = Self.typed + (Self.suggestion as NSString).substring(to: taken)
                drawText(host, at: CGPoint(x: textLeft, y: baseline), font: font, color: hostTextColor(dark: dark), in: context)
                let caretX = textLeft + width(of: host, font: font)
                context.setFillColor(CGColor(srgbRed: 0.18, green: 0.49, blue: 0.96, alpha: 1))
                context.fill(CGRect(x: caretX - 0.75, y: caretTop - caretHeight, width: 1.5, height: caretHeight))
                if let ghost = layout(consumed: taken) {
                    ghostView.content = GhostTextPanelView.Content(
                        layout: ghost,
                        textColor: GhostTextPalette.automaticText(dark: dark),
                        keycapLabel: "tab",
                        panelOrigin: .zero,
                        isDarkAppearance: dark,
                        nextUnitRange: NextTabUnit.range(in: Self.suggestion, consumedUTF16: taken)
                    )
                    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                    ghostView.draw(ghostView.bounds)
                    NSGraphicsContext.current = nil
                }
                // The bursts as Core Animation shows them at this moment.
                canvas.timeOffset = time
                CATransaction.flush()
                try XCTUnwrap(canvas.presentation()).render(in: context)
            }
        }
    }

    /// A frozen layer (speed 0) in an offscreen window, so `timeOffset` picks the moment its
    /// animations show and its presentation can be drawn.
    private func effectCanvas() throws -> CALayer {
        let window = NSWindow(
            contentRect: CGRect(origin: CGPoint(x: -4000, y: -4000), size: Self.rowSize),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        let view = NSView(frame: CGRect(origin: .zero, size: Self.rowSize))
        view.wantsLayer = true
        window.contentView = view
        window.orderBack(nil)
        addTeardownBlock { window.orderOut(nil) }
        let canvas = CALayer()
        canvas.frame = view.bounds
        canvas.speed = 0
        try XCTUnwrap(view.layer).addSublayer(canvas)
        return canvas
    }

    // MARK: - Drawing

    private func drawFrame(_ draw: (CGContext) throws -> Void) throws -> CGImage {
        let size = CGSize(width: Self.rowSize.width * Self.scale, height: Self.rowSize.height * Self.scale)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.scaleBy(x: Self.scale, y: Self.scale)
        try draw(context)
        return try XCTUnwrap(context.makeImage())
    }

    private func drawField(_ field: CGRect, in context: CGContext, dark: Bool) {
        func gray(_ light: CGFloat, _ night: CGFloat) -> CGColor {
            let white = dark ? night : light
            return CGColor(srgbRed: white, green: white, blue: white + 0.01, alpha: 1)
        }
        context.setFillColor(gray(0.96, 0.11))
        context.fill(CGRect(origin: .zero, size: Self.rowSize))
        let path = CGPath(roundedRect: field, cornerWidth: 10, cornerHeight: 10, transform: nil)
        context.addPath(path)
        context.setFillColor(gray(0.99, 0.17))
        context.fillPath()
        context.addPath(path)
        context.setStrokeColor(gray(0.85, 0.27))
        context.setLineWidth(1)
        context.strokePath()
    }

    private func drawLabel(_ label: String, in context: CGContext, dark: Bool) {
        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let color = NSColor(white: dark ? 0.75 : 0.35, alpha: 1)
        drawText(label, at: CGPoint(x: 18, y: 36), font: font, color: color, in: context)
    }

    private func drawText(_ text: String, at point: CGPoint, font: NSFont, color: NSColor, in context: CGContext) {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]))
        context.textPosition = point
        CTLineDraw(line, context)
    }

    private func hostTextColor(dark: Bool) -> NSColor {
        dark ? NSColor(srgbRed: 0.95, green: 0.95, blue: 0.97, alpha: 1) : NSColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1)
    }

    private func width(of text: String, font: NSFont) -> CGFloat {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        return CTLineGetTypographicBounds(line, nil, nil, nil)
    }

    // MARK: - Output

    private func writeGIF(_ frames: [CGImage], to url: URL) throws {
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, frames.count, nil))
        CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let delay = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1 / Self.framesPerSecond]] as CFDictionary
        for frame in frames {
            CGImageDestinationAddImage(destination, frame, delay)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination), "Could not write \(url.lastPathComponent)")
    }
}
