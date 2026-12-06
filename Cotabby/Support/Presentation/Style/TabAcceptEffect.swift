import CoreGraphics
import Foundation

/// File overview:
/// The sparks a Tab accept throws off the word it just accepted: the optional celebration Tako Tab
/// plays over the host's text, Takode's forge sparks (its typing effect) brought to Tab. This file
/// only plans a burst. Given the accepted word's box, its length and the look, it returns every
/// spark with its whole flight already decided (positions, opacity, scale and heading at even
/// points of its life), so the same plan can be handed to Core Animation on screen
/// (`TabAcceptEffectController`) or drawn frame by frame offscreen for review, and tested without
/// either.
///
/// The burst grows with the word: a one-letter accept throws two sparks and a word of ten letters
/// or more six, flung a little farther (`strength`), so taking a long word feels a little bigger
/// than taking "a". Sparks fly up off the word and lean left: the rest of the suggestion goes on
/// to the right of the caret on the same line, and a burst flung right (as Takode's is) would fly
/// across the words the next Tab takes.
nonisolated enum TabAcceptEffect {
    /// One spark, with its flight decided. Coordinates are Cocoa (y up), in the same space as the
    /// word box the plan was made for.
    struct Particle: Equatable, Sendable {
        /// A round spark, or a short streak drawn along its path.
        let isStreak: Bool
        let size: CGSize
        /// Fill, and the brighter core drawn at its centre (a streak's leading end).
        let color: RGBA
        let core: RGBA
        /// A soft glow around it, so it lights up like an ember; nil draws it crisp.
        let glow: RGBA?
        /// Seconds after the accept it appears, and how long it lives.
        let delay: TimeInterval
        let duration: TimeInterval
        /// Centre positions at even points of its life, first to last.
        let positions: [CGPoint]
        let opacity: [CGFloat]
        let scale: [CGFloat]
        /// Heading in radians at the same points (a streak points along its path; a dot keeps 0).
        let rotation: [CGFloat]
    }

    /// How sparks look: glowing embers that cool and fade, or crisp vermilion that shrinks away.
    enum Look: Equatable, Sendable {
        case ember
        case vermilion
    }

    /// An sRGB colour with alpha, kept as plain numbers so the plan stays independent of AppKit.
    struct RGBA: Equatable, Sendable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init(hex: UInt32, alpha: CGFloat = 1) {
            red = CGFloat((hex >> 16) & 0xFF) / 255
            green = CGFloat((hex >> 8) & 0xFF) / 255
            blue = CGFloat(hex & 0xFF) / 255
            self.alpha = alpha
        }

        var cgColor: CGColor {
            CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
        }
    }

    /// The longest any spark lives, delay included: how long the effect's panel must stay up.
    static let longestLife: TimeInterval = 0.6

    /// How far past the word box a burst may reach, in points: the margin its panel needs.
    static let reach: CGFloat = 90

    /// How strong a burst is for a word of `length` letters, from 0 (one letter) to 1 (ten or more).
    static func strength(wordLength length: Int) -> CGFloat {
        min(max(CGFloat(length - 1) / 9, 0), 1)
    }

    /// The burst for accepting a word drawn in `wordBox` (its glyph box: left and right ends of the
    /// letters, descender to ascender) with `wordLength` letters, in `look`. `seed` makes it
    /// repeatable; on screen it changes per accept so no two bursts look the same.
    ///
    /// Two to six sparks, a third of them streaks, thrown up off the top of the word on the arc
    /// Takode's sparks fly, burning out in about a third of a second. Embers glow and fade as they
    /// cool; vermilion sparks are crisp and shrink to nothing (fading them out over a light page
    /// turned them into pink dust in Takode).
    static func particles(wordBox: CGRect, wordLength: Int, look: Look, seed: UInt64) -> [Particle] {
        guard wordBox.width > 0, wordBox.height > 0 else { return [] }
        var random = SeededRandom(seed: seed)
        let strength = strength(wordLength: wordLength)
        let count = 2 + Int((4 * strength).rounded())
        return (0..<count).map { index -> Particle in
            let streak = index % 3 == 0
            // Spread over the word, leaning to its end, where the caret now is.
            let start = CGPoint(
                x: wordBox.minX + wordBox.width * random.between(0.3, 0.95),
                y: wordBox.maxY - wordBox.height * 0.25
            )
            // Mostly up, fanning out more to the left, away from the words still to come (Cocoa
            // angles: 0 is right, pi/2 straight up).
            let angle = random.between(.pi / 2 - 0.5, .pi / 2 + 0.8)
            let speed = random.between(34, 58) * (0.85 + 0.5 * strength)
            let path = ballistic(from: start, angle: angle, speed: speed, gravity: 60)
            let base = streak ? CGSize(width: 6 + 2 * strength, height: 1.6) : CGSize(width: 2.8, height: 2.8)
            let ember = look == .ember
            return Particle(
                isStreak: streak,
                size: ember ? base : CGSize(width: base.width * 1.2, height: base.height * 1.2),
                color: ember ? RGBA(hex: 0xFFA640) : RGBA(hex: 0xF05A1C),
                core: ember ? RGBA(hex: 0xFFE7B0) : RGBA(hex: 0xFFB04A),
                glow: ember ? RGBA(hex: 0xFF5A1E, alpha: 0.6) : nil,
                delay: TimeInterval(random.between(0, 0.03)),
                duration: TimeInterval(random.between(0.26, 0.38) * (1 + 0.2 * strength)),
                positions: path,
                opacity: ember ? [0, 1, 1, 0.95, 0.6, 0] : [0, 1, 1, 1, 1, 1],
                scale: ember ? [1, 1, 0.9, 0.85, 0.75, 0.65] : [1, 1, 0.9, 0.7, 0.4, 0],
                rotation: streak ? headings(path) : Array(repeating: 0, count: path.count)
            )
        }
    }

    // MARK: - Paths

    /// Six points of a throw from `start`: `speed` points along `angle` over the flight, pulled
    /// down by `gravity` points, the arc Takode's sparks fly (`ballisticPath`), in Cocoa's y-up.
    private static func ballistic(from start: CGPoint, angle: CGFloat, speed: CGFloat, gravity: CGFloat) -> [CGPoint] {
        (0...5).map { step in
            let progress = CGFloat(step) / 5
            return CGPoint(
                x: start.x + cos(angle) * speed * progress,
                y: start.y + sin(angle) * speed * progress - 0.5 * gravity * progress * progress
            )
        }
    }

    /// The direction of travel at each point, so a streak is drawn along its path.
    private static func headings(_ path: [CGPoint]) -> [CGFloat] {
        path.indices.map { index in
            let from = path[max(index - 1, 0)]
            let to = path[min(index + 1, path.count - 1)]
            return atan2(to.y - from.y, to.x - from.x)
        }
    }
}

/// A small repeatable random source (SplitMix64), so a burst can be replayed exactly in tests and
/// offscreen renders.
nonisolated struct SeededRandom {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }

    /// A value evenly between `least` and `most`.
    mutating func between(_ least: CGFloat, _ most: CGFloat) -> CGFloat {
        least + (most - least) * CGFloat(Double(next() >> 11) / Double(1 << 53))
    }
}
