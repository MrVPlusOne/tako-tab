import AppKit
import Carbon.HIToolbox
import Foundation
import Logging

/// File overview:
/// Tracks whether the active keyboard input source is a *composing* IME (Japanese kana, Chinese,
/// Korean, Vietnamese, ...). `SuggestionInserter` reads this to pick an IME-safe way to commit an
/// accepted suggestion: a synthetic Unicode keystroke gets re-absorbed into composition by an active
/// IME (the keycode-0 event re-enters the input method instead of landing as literal text), so when
/// this is true the inserter writes through Accessibility / paste instead. The classification rule is
/// the pure `CompositionInputModeClassifier`; this type owns the live read and the change subscription.
///
/// Out-of-process, Cotabby cannot inspect another app's `NSTextInputContext` or marked range, so the
/// only robust signal is which input source is selected. We read it via Text Input Sources (TIS) and
/// refresh on the distributed `kTISNotifySelectedKeyboardInputSourceChanged` notification, which fires
/// on every input-source AND mode switch (each IME mode is its own selectable source). Caching there
/// keeps `isComposingIMEActive` a synchronous, allocation-free read on the accept path.
@MainActor
final class KeyboardInputSourceMonitor {
    /// True while a composing input method is selected. Cached; refreshed on the input-source change
    /// notification, so reads at accept time are cheap and (since switching sources fires the
    /// notification first) current.
    private(set) var isComposingIMEActive = false
    /// True while a Chinese pinyin input method is selected (`PinyinInputSources`), for pinyin
    /// suggestions. Refreshed with `isComposingIMEActive`.
    private(set) var isPinyinInputSourceActive = false

    var onInputSourceChanged: (() -> Void)?
    private var inputMethodBundleID: String?

    /// WeChat exposes its open candidate list as an AX system dialog. Query only the selected
    /// input method and only when literal echoed letters are otherwise ambiguous. No candidate
    /// strings or other applications’ window contents are needed.
    var hasCandidateDialog: Bool {
        guard isPinyinInputSourceActive, let inputMethodBundleID else { return false }
        return NSRunningApplication.runningApplications(withBundleIdentifier: inputMethodBundleID).contains { app in
            AXHelper.windows(forApplicationPID: app.processIdentifier).contains { window in
                AXHelper.stringValue(for: kAXSubroleAttribute as CFString, on: window) == kAXSystemDialogSubrole as String
            }
        }
    }

    private var observer: NSObjectProtocol?
    private var lastSourceID: String?
    private var lastModeID: String?

    init() {
        refresh()
        // Delivered on the main queue, so the
        // MainActor-isolated callback runs without an extra hop under the project's main-actor
        // default isolation.
        observer = DistributedNotificationCenter.default().addObserver(
            forName: Self.selectedInputSourceChangedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // Same main-queue delivery contract as above; assumeIsolated makes it checkable.
            MainActor.assumeIsolated {
                self?.handleInputSourceChanged()
            }
        }
    }

    deinit {
        if let observer {
            DistributedNotificationCenter.default().removeObserver(observer)
        }
    }

    /// `kTISNotifySelectedKeyboardInputSourceChanged` bridged to a `Notification.Name`.
    private static let selectedInputSourceChangedNotification = Notification.Name(
        kTISNotifySelectedKeyboardInputSourceChanged as String
    )

    private func handleInputSourceChanged() {
        let wasComposing = isComposingIMEActive
        let wasPinyin = isPinyinInputSourceActive
        let previousSource = lastSourceID, previousMode = lastModeID
        refresh()
        if previousSource != lastSourceID || previousMode != lastModeID || wasPinyin != isPinyinInputSourceActive {
            onInputSourceChanged?()
        }
        if wasComposing != isComposingIMEActive || wasPinyin != isPinyinInputSourceActive {
            let source = lastSourceID ?? "none", mode = lastModeID ?? "none"
            // swiftlint:disable:next line_length
            CotabbyLogger.app.info("Input source changed: composing=\(self.isComposingIMEActive) pinyin=\(self.isPinyinInputSourceActive) source=\(source) mode=\(mode)")
        }
    }

    /// Reads the current keyboard input source via TIS and recomputes `isComposingIMEActive`.
    private func refresh() {
        guard let unmanagedSource = TISCopyCurrentKeyboardInputSource() else {
            isComposingIMEActive = false
            isPinyinInputSourceActive = false
            return
        }
        let source = unmanagedSource.takeRetainedValue()

        let isKeyboardLayout = Self.stringProperty(source, kTISPropertyInputSourceType)
            == (kTISTypeKeyboardLayout as String)
        let inputModeID = Self.stringProperty(source, kTISPropertyInputModeID)

        isComposingIMEActive = CompositionInputModeClassifier.isComposingInputMode(
            isKeyboardLayout: isKeyboardLayout,
            inputModeID: inputModeID
        )
        inputMethodBundleID = Self.stringProperty(source, kTISPropertyBundleID)
        let sourceID = Self.stringProperty(source, kTISPropertyInputSourceID)
        lastSourceID = sourceID
        lastModeID = inputModeID
        isPinyinInputSourceActive = isComposingIMEActive
            && PinyinInputSources.isPinyin(sourceID: sourceID, inputModeID: inputModeID)
    }

    /// Reads a CFString-valued TIS property as a Swift `String`. `TISGetInputSourceProperty` returns a
    /// non-owning `void *` into the source, so the value is bridged with `takeUnretainedValue()`.
    private static func stringProperty(_ source: TISInputSource, _ key: CFString) -> String? {
        guard let pointer = TISGetInputSourceProperty(source, key) else {
            return nil
        }
        return Unmanaged<CFString>.fromOpaque(pointer).takeUnretainedValue() as String
    }
}
