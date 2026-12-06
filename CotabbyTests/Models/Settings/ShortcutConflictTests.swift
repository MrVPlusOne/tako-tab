import XCTest
@testable import Cotabby

/// Locks down the duplicate-shortcut guard that keeps the three keybindings unambiguous.
///
/// The original bug: the global-toggle hotkey was excluded from any conflict check, so a user could
/// bind it to a key already used by an accept binding. The head-inserted accept tap then consumed
/// the shared key before the toggle tap saw it, so Toggle Tabby silently did nothing.
/// `conflictingShortcutName` is the single source of truth the recorder consults to refuse such a
/// binding up front.
@MainActor
final class ShortcutConflictTests: XCTestCase {

    /// A combo already owned by another action is reported, keyed by that action's display name.
    func test_conflict_reportsActionOwningTheCombo() {
        let model = makeModel()
        model.setFullAcceptanceKey(keyCode: 36, modifiers: [.command], label: "⌘Return")
        // Binding the toggle to the same key as Accept Entire Suggestion must be flagged.
        let conflict = model.conflictingShortcutName(
            keyCode: 36,
            modifiers: [.command],
            excluding: .toggleTabby
        )
        XCTAssertEqual(conflict, "Accept Entire Suggestion")
    }

    /// An action never conflicts with itself, so re-recording the same key for the same binding is
    /// allowed (e.g. confirming the current value).
    func test_conflict_excludesTheActionBeingEdited() {
        let model = makeModel()
        let conflict = model.conflictingShortcutName(
            keyCode: model.acceptanceKeyCode,
            modifiers: model.acceptanceKeyModifiers,
            excluding: .acceptWord
        )
        XCTAssertNil(conflict)
    }

    /// A free combo (default Accept Word is Tab; some other key is unused) reports no conflict.
    func test_conflict_allowsUnusedCombo() {
        let model = makeModel()
        // keyCode 49 is Space, unused by any default binding.
        let conflict = model.conflictingShortcutName(
            keyCode: 49,
            modifiers: [],
            excluding: .toggleTabby
        )
        XCTAssertNil(conflict)
    }

    /// The disabled sentinel never conflicts: multiple actions may be left unbound at once.
    func test_conflict_ignoresDisabledSentinel() {
        let model = makeModel()
        let conflict = model.conflictingShortcutName(
            keyCode: SuggestionSettingsStore.disabledKeyCode,
            modifiers: [],
            excluding: .toggleTabby
        )
        XCTAssertNil(conflict)
    }

    /// Same key but different modifiers is a distinct binding and must not be flagged.
    func test_conflict_treatsModifierSetsAsDistinct() {
        let model = makeModel()
        model.setFullAcceptanceKey(keyCode: 36, modifiers: [.command], label: "⌘Return")
        // Full-accept is ⌘Return; ⌘⇧Return is a different binding.
        let conflict = model.conflictingShortcutName(
            keyCode: 36,
            modifiers: [.command, .shift],
            excluding: .toggleTabby
        )
        XCTAssertNil(conflict)
    }

    // MARK: - Per-app override scoping

    // MARK: - Helpers

    private func makeModel() -> SuggestionSettingsModel {
        SuggestionSettingsModel(configuration: .standard, userDefaults: IsolatedUserDefaults.make())
    }
}
