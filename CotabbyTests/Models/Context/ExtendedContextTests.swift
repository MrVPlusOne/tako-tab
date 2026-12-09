import XCTest
@testable import Cotabby

/// Tests for the free-form Extended Context setting and how it renders into the prompt.
///
/// Three contracts are locked down here:
/// 1. The settings setter length-caps but does NOT trim whitespace mid-edit (the bug fix that
///    let the user type a space at the end of a word in the editor binding).
/// 2. The factory trims once per request and collapses whitespace-only blobs back to "no value"
///    so an empty editor never produces a heading-only section in the prompt.
/// 3. The llama prompt carries the reference-notes block with the same subordination guard the
///    custom-rules block uses.
@MainActor
final class ExtendedContextTests: XCTestCase {

    // MARK: - settings model

    /// Whitespace is NOT trimmed in the setter. If this test starts failing, the editor binding
    /// will stop letting the user type a trailing space inside a word (the original bug report).
    func test_setExtendedContext_preservesTrailingSpaceMidEdit() {
        let defaults = IsolatedUserDefaults.make()
        let model = SuggestionSettingsModel(configuration: .standard, userDefaults: defaults)

        model.set(\.context.extendedContext, "Hello ")

        XCTAssertEqual(model.extendedContext, "Hello ")
    }

    func test_setExtendedContext_preservesInternalWhitespaceAndNewlines() {
        let defaults = IsolatedUserDefaults.make()
        let model = SuggestionSettingsModel(configuration: .standard, userDefaults: defaults)

        model.set(\.context.extendedContext, "Glossary:\n- meow: cat sound\n- woof: dog sound\n")

        XCTAssertEqual(model.extendedContext, "Glossary:\n- meow: cat sound\n- woof: dog sound\n")
    }

    func test_setExtendedContext_truncatesAtMaximumCharacters() {
        let defaults = IsolatedUserDefaults.make()
        let model = SuggestionSettingsModel(configuration: .standard, userDefaults: defaults)
        let huge = String(repeating: "a", count: SuggestionSettingsStore.maximumExtendedContextCharacters + 250)

        model.set(\.context.extendedContext, huge)

        XCTAssertEqual(model.extendedContext.count, SuggestionSettingsStore.maximumExtendedContextCharacters)
    }

    func test_setExtendedContext_emptyStringClearsPersistedValue() {
        let defaults = IsolatedUserDefaults.make()
        let model = SuggestionSettingsModel(configuration: .standard, userDefaults: defaults)

        model.set(\.context.extendedContext, "temporary")
        model.set(\.context.extendedContext, "")

        XCTAssertEqual(model.extendedContext, "")
        let reloaded = SuggestionSettingsModel(configuration: .standard, userDefaults: defaults)
        XCTAssertEqual(reloaded.extendedContext, "")
    }

    // MARK: - request factory

    /// The factory trims (so the prompt doesn't carry stray leading/trailing whitespace) and
    /// collapses whitespace-only content back to nil so renderers can skip the section entirely.
    func test_buildRequest_collapsesWhitespaceOnlyExtendedContextToNil() {
        let context = CotabbyTestFixtures.focusedInputContext(precedingText: "Hello")
        let settings = CotabbyTestFixtures.settingsSnapshot(extendedContext: "   \n\t  ")

        let result = SuggestionRequestFactory.buildRequest(
            context: context,
            settings: settings,
            configuration: .standard
        )

        XCTAssertNil(result.request.extendedContext)
    }

    func test_buildRequest_stampsTrimmedExtendedContextOnRequest() {
        let context = CotabbyTestFixtures.focusedInputContext(precedingText: "Hello")
        let settings = CotabbyTestFixtures.settingsSnapshot(
            extendedContext: "\n  Glossary: meow = cat sound \n"
        )

        let result = SuggestionRequestFactory.buildRequest(
            context: context,
            settings: settings,
            configuration: .standard
        )

        XCTAssertEqual(result.request.extendedContext, "Glossary: meow = cat sound")
    }

    func test_buildRequest_threadsExtendedContextIntoLlamaPromptPreview() {
        let context = CotabbyTestFixtures.focusedInputContext(precedingText: "Hello")
        let settings = CotabbyTestFixtures.settingsSnapshot(
            selectedEngine: .llamaOpenSource,
            extendedContext: "RULE: Every other word should be 'meow'"
        )

        let result = SuggestionRequestFactory.buildRequest(
            context: context,
            settings: settings,
            configuration: .standard
        )

        XCTAssertTrue(result.promptPreview.contains("Notes the writer keeps in mind:"))
        XCTAssertTrue(result.promptPreview.contains("RULE: Every other word should be 'meow'"))
    }
}
