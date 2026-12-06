import AppKit
import XCTest
@testable import Cotabby

/// Tests for the lazily loaded, LRU-bounded word-list cache. Lists are supplied through
/// `loadForTesting` or an injected resource loader, so no bundled list is read.
final class WordListStoreTests: XCTestCase {
    func test_completionCandidatesAreEmptyWhileColdAndRankedOnceLoaded() {
        let store = WordListStore(preloadLanguage: nil, resourceLoader: { _ in nil })
        XCTAssertEqual(store.completionCandidates(for: "rec", language: .english), [])

        store.loadForTesting(contents: "receive 8000\nrecent 9000\nrecipe 100\nseparate 4000")

        // Highest frequency first, capped at two candidates.
        XCTAssertEqual(store.completionCandidates(for: "rec", language: .english).map(\.word), ["recent", "receive"])
    }

    func test_keepsLanguageListsSeparate() {
        let store = WordListStore(preloadLanguage: nil)
        store.loadForTesting(contents: "gift 1000\ngive 500", language: .english)
        store.loadForTesting(contents: "gibt 1000\ngift 10", language: .german)

        XCTAssertEqual(store.completionCandidates(for: "gib", language: .english), [])
        XCTAssertEqual(store.completionCandidates(for: "gib", language: .german).map(\.word), ["gibt"])
    }

    func test_evictsLeastRecentlyUsedLanguageAtCacheLimit() {
        let store = WordListStore(cacheLimit: 2, preloadLanguage: nil)
        store.loadForTesting(contents: "the 1000", language: .english)
        store.loadForTesting(contents: "das 1000", language: .german)

        // Touch English after German so German becomes the least-recently-used entry.
        _ = store.completionCandidates(for: "the", language: .english)
        store.loadForTesting(contents: "hola 1000", language: .spanish)

        XCTAssertEqual(store.cachedLanguagesForTesting, [.english, .spanish])
    }

    func test_cacheLimitIsClampedToAtLeastOneLanguage() {
        let store = WordListStore(cacheLimit: 0, preloadLanguage: nil)
        store.loadForTesting(contents: "the 1000", language: .english)
        store.loadForTesting(contents: "das 1000", language: .german)

        XCTAssertEqual(store.cachedLanguagesForTesting, [.german])
    }

    func test_preloadLanguageLoadsAtInit() {
        let loaded = expectation(description: "preload requested")
        _ = WordListStore(preloadLanguage: .german, resourceLoader: { language in
            XCTAssertEqual(language, .german)
            loaded.fulfill()
            return nil
        })

        wait(for: [loaded], timeout: Self.backgroundLoadTimeout)
    }

    func test_coldLookupsShareOneBackgroundLoadThenServeCandidates() {
        let calls = Locked(0)
        let release = DispatchSemaphore(value: 0)
        let store = WordListStore(preloadLanguage: nil, resourceLoader: { _ in
            calls.withLock { $0 += 1 }
            // Hold the load open so the second lookup definitely arrives while it is in flight.
            release.wait()
            return "bonjour 1000\nbonsoir 500"
        })

        XCTAssertEqual(store.completionCandidates(for: "bonj", language: .french), [])
        XCTAssertEqual(store.completionCandidates(for: "bonj", language: .french), [])
        release.signal()

        XCTAssertTrue(waitUntil { store.cachedLanguagesForTesting == [.french] }, "load never published")
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(store.completionCandidates(for: "bonj", language: .french).map(\.word), ["bonjour"])
    }

    func test_missingResourceFailsOpenAndCachesNothing() {
        let loaderConsulted = expectation(description: "resource loader consulted for the missing language")
        // The retry below may legitimately schedule a second load once the failed one has been
        // forgotten; over-fulfillment is therefore expected behavior, not a test error.
        loaderConsulted.assertForOverFulfill = false
        let store = WordListStore(preloadLanguage: nil, resourceLoader: { language in
            XCTAssertEqual(language, .italian)
            loaderConsulted.fulfill()
            return nil
        })

        // The first lookup schedules the background load; no index is ready yet.
        XCTAssertEqual(store.completionCandidates(for: "cia", language: .italian), [])

        wait(for: [loaderConsulted], timeout: Self.backgroundLoadTimeout)

        // A failed load publishes nothing: lookups keep failing open and the cache stays empty.
        XCTAssertEqual(store.completionCandidates(for: "cia", language: .italian), [])
        XCTAssertEqual(store.cachedLanguagesForTesting, [])
    }

    /// Background loads share the global utility queue with other tests' list builds, which can
    /// take seconds each on a CI runner, so the ceiling is generous; waits return as soon as the
    /// condition holds.
    private static let backgroundLoadTimeout: TimeInterval = 60

    private func waitUntil(timeout: TimeInterval = WordListStoreTests.backgroundLoadTimeout, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return condition()
    }
}
