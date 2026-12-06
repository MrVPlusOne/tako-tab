import Foundation
import Logging

/// File overview:
/// Owns the bundled word lists (`SpellingDictionaryLanguage`), each as a `WordPrefixIndex` that
/// finishes a word the model left unfinished (`WordCompletionFallback`). A list holds about 80,000
/// words, so it loads on a background queue only when first asked for; until it is ready, lookups
/// return nothing and the word is left to the model.
///
/// `nonisolated` + `@unchecked Sendable` (mirroring `LlamaRuntimeCore`/`JSONLFileWriter`) because the
/// builds run off the main actor while lookups come from it. The lock protects the index cache,
/// whose per-language load state and LRU order live in `BoundedLoadCache`. Each index is immutable
/// before it enters the cache, so readers can query a retained one after releasing the lock.
nonisolated final class WordListStore: @unchecked Sendable {
    typealias ResourceLoader = @Sendable (SpellingDictionaryLanguage) -> String?

    private let lock = NSLock()
    private let resourceLoader: ResourceLoader
    /// Guarded by `lock`.
    private var indexes: BoundedLoadCache<SpellingDictionaryLanguage, WordPrefixIndex>

    /// `preloadLanguage` loads one list at init; nil leaves every list cold until it is asked for.
    init(
        cacheLimit: Int = 2,
        preloadLanguage: SpellingDictionaryLanguage? = .english,
        resourceLoader: ResourceLoader? = nil
    ) {
        self.indexes = BoundedLoadCache(limit: cacheLimit)
        self.resourceLoader = resourceLoader ?? Self.bundledContents(for:)

        if let preloadLanguage {
            _ = indexOrRequestLoad(for: preloadLanguage)
        }
    }

    /// Returns no candidates while the language is cold; the first ask starts its background load.
    func completionCandidates(for prefix: String, language: SpellingDictionaryLanguage) -> [WordPrefixIndex.Candidate] {
        indexOrRequestLoad(for: language)?.candidates(for: prefix) ?? []
    }

    /// Test seam: synchronously publishes a small in-memory list without touching the bundle.
    func loadForTesting(
        contents: String,
        language: SpellingDictionaryLanguage = .english
    ) {
        let built = buildIndex(contents: contents, language: language)
        lock.lock()
        indexes.publish(built, for: language)
        lock.unlock()
    }

    /// Test-only visibility into the bounded cache. The sorted result avoids exposing LRU order.
    var cachedLanguagesForTesting: [SpellingDictionaryLanguage] {
        lock.lock()
        let languages = indexes.readyKeys.sorted { $0.rawValue < $1.rawValue }
        lock.unlock()
        return languages
    }

    /// Returns the language's index when it is ready. A cold language starts its background load
    /// (once) and returns nil.
    private func indexOrRequestLoad(for language: SpellingDictionaryLanguage) -> WordPrefixIndex? {
        lock.lock()
        let lookup = indexes.lookup(language)
        lock.unlock()

        switch lookup {
        case .ready(let ready):
            return ready
        case .startLoad:
            loadInBackground(language)
            return nil
        case .loading:
            return nil
        }
    }

    private func loadInBackground(_ language: SpellingDictionaryLanguage) {
        DispatchQueue.global(qos: .utility).async { [self] in
            guard let contents = resourceLoader(language) else {
                lock.lock()
                indexes.loadFailed(for: language)
                lock.unlock()
                CotabbyLogger.app.error("Word list resource \(language.resourceName).txt not found in bundle")
                return
            }

            let built = buildIndex(contents: contents, language: language)
            lock.lock()
            indexes.publish(built, for: language)
            lock.unlock()
            CotabbyLogger.app.info("Loaded the \(language.displayName) word list")
        }
    }

    /// The list is lowercased in its own locale before the index reads it, so a typed prefix
    /// lowercased the same way reaches entries the source list capitalized.
    private func buildIndex(contents: String, language: SpellingDictionaryLanguage) -> WordPrefixIndex {
        let normalized = SpellingDictionaryCaseNormalizer.lowercased(contents, locale: language.caseLocale)
        return WordPrefixIndex(contents: normalized, locale: language.caseLocale)
    }

    private static func bundledContents(for language: SpellingDictionaryLanguage) -> String? {
        guard let url = resourceURL(for: language) else {
            return nil
        }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    /// Xcode may flatten resources or preserve their source folder, so probe both bundle layouts.
    private static func resourceURL(
        for language: SpellingDictionaryLanguage,
        in bundle: Bundle = .main
    ) -> URL? {
        bundle.url(forResource: language.resourceName, withExtension: "txt")
            ?? bundle.url(
                forResource: language.resourceName,
                withExtension: "txt",
                subdirectory: "SpellingDictionaries"
            )
            ?? bundle.url(
                forResource: language.resourceName,
                withExtension: "txt",
                subdirectory: "Resources/SpellingDictionaries"
            )
    }
}
