import CoreGraphics
import XCTest
@testable import Cotabby

final class TabAcceptEffectTests: XCTestCase {
    private let word = CGRect(x: 100, y: 200, width: 60, height: 18)

    func test_strengthGrowsWithTheWordAndStopsAtTenLetters() {
        XCTAssertEqual(TabAcceptEffect.strength(wordLength: 1), 0)
        XCTAssertLessThan(TabAcceptEffect.strength(wordLength: 3), TabAcceptEffect.strength(wordLength: 7))
        XCTAssertEqual(TabAcceptEffect.strength(wordLength: 10), 1)
        XCTAssertEqual(TabAcceptEffect.strength(wordLength: 25), 1)
    }

    func test_longerWordsThrowMoreSparks() {
        XCTAssertEqual(TabAcceptEffect.particles(wordBox: word, wordLength: 1, look: .ember, seed: 3).count, 2)
        XCTAssertEqual(TabAcceptEffect.particles(wordBox: word, wordLength: 11, look: .ember, seed: 3).count, 6)
    }

    func test_anEmptyWordBoxThrowsNothing() {
        XCTAssertTrue(TabAcceptEffect.particles(wordBox: .zero, wordLength: 4, look: .ember, seed: 1).isEmpty)
    }

    func test_theSameSeedPlansTheSameBurst() {
        let first = TabAcceptEffect.particles(wordBox: word, wordLength: 6, look: .vermilion, seed: 42)
        XCTAssertEqual(first, TabAcceptEffect.particles(wordBox: word, wordLength: 6, look: .vermilion, seed: 42))
        XCTAssertNotEqual(first, TabAcceptEffect.particles(wordBox: word, wordLength: 6, look: .vermilion, seed: 43))
    }

    /// The panel is the word box grown by `reach` and stays up for `longestLife`; no spark may fly
    /// out of it or outlive it.
    func test_everyBurstStaysInsideItsPanelAndItsLifetime() {
        let panel = word.insetBy(dx: -TabAcceptEffect.reach, dy: -TabAcceptEffect.reach)
        for look in [TabAcceptEffect.Look.ember, .vermilion] {
            for length in [1, 5, 14] {
                for seed in UInt64(1)...30 {
                    for particle in TabAcceptEffect.particles(wordBox: word, wordLength: length, look: look, seed: seed) {
                        XCTAssertLessThanOrEqual(particle.delay + particle.duration, TabAcceptEffect.longestLife)
                        for point in particle.positions {
                            XCTAssertTrue(panel.insetBy(dx: 12, dy: 12).contains(point), "\(point)")
                        }
                        XCTAssertEqual(particle.opacity.count, particle.positions.count)
                        XCTAssertEqual(particle.scale.count, particle.positions.count)
                        XCTAssertEqual(particle.rotation.count, particle.positions.count)
                    }
                }
            }
        }
    }

    /// No spark falls into the line below or flies out over the rest of the suggestion, which goes
    /// on to the right of the caret on the same line.
    func test_sparksKeepAboveTheLineAndOffTheWordsAfterIt() {
        for seed in UInt64(1)...40 {
            for particle in TabAcceptEffect.particles(wordBox: word, wordLength: 9, look: .ember, seed: seed) {
                for point in particle.positions {
                    XCTAssertGreaterThanOrEqual(point.y, word.midY, "dipped below the line")
                    if point.y < word.maxY + 4 {
                        XCTAssertLessThanOrEqual(point.x, word.maxX + 6, "crossed the next words")
                    }
                }
            }
        }
    }
}
