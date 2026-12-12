import AppKit
import Logging

/// Screenshot temporarily takes keyboard focus away from the editor, sometimes into
/// its thumbnail after the rectangle is gone. Keep the visible pinyin offer pinned during
/// this handoff. Its old text anchor and the IME's live state determine whether it can be
/// accepted on return; the system's new focus epoch by itself says nothing about either.
extension SuggestionCoordinator {
    func resumePinyinTypingIfNeeded(_ kind: CapturedInputEvent.Kind) {
        guard kind != .other, kind != .acceptance else { return }
        if pinyinState.restoredBareCaret {
            endPinyinComposition(reason: "New typing after screenshot cancelled the input method")
        }
        pinyinState.sawScreenCapture = false
        pinyinState.waitForEditor?.cancel()
        pinyinState.waitForEditor = nil
    }

    func screenshotOwnsPinyinKey() -> Bool {
        guard pinyinState.offer != nil, let frozen = pinyinState.frozenContext else { return false }
        let windows = pinyinScreenshotWindows()
        if !windows.selection.isEmpty {
            rememberScreenCapture()
            return true
        }
        guard pinyinState.sawScreenCapture || focusModel.snapshot.bundleIdentifier == SystemScreenshotWindows.bundleID else { return false }
        focusModel.refreshNow()
        let live = focusModel.snapshot
        return captureOwnsFocus(live, windows: windows, host: frozen.bundleIdentifier)
            || (live.context == nil && holdsPinyinForScreenCapture(live))
    }

    private func captureOwnsFocus(_ snapshot: FocusSnapshot, windows: SystemScreenshotWindows, host: String) -> Bool {
        let owner = snapshot.bundleIdentifier
        if owner == SystemScreenshotWindows.bundleID { return true }
        let hostOrCaptureInFront = windows.frontmostBundle == host || windows.frontmostBundle == SystemScreenshotWindows.bundleID
        if !windows.selection.isEmpty { return owner == host || hostOrCaptureInFront }
        // The host can stay frontmost while a remote screenshot control serves AX focus.
        // A small thumbnail beside an actual, focused host field does not own its keys.
        return pinyinState.sawScreenCapture && !windows.visible.isEmpty && hostOrCaptureInFront && owner != host
    }

    /// Suspend a visible offer while the screenshot tool owns focus. Its thumbnail can
    /// briefly take focus *after* the selection windows disappear. Conversely, a thumbnail
    /// sitting beside a usable editor must not monopolize Tab.
    func holdsPinyinForScreenCapture(_ snapshot: FocusSnapshot) -> Bool {
        guard pinyinState.offer != nil, let frozen = pinyinState.frozenContext else { return false }
        let windows = pinyinScreenshotWindows()
        let owner = snapshot.bundleIdentifier ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let originalHost = owner == frozen.bundleIdentifier
        // A web-app window may briefly publish its browser's AX owner during the handoff.
        // That is a reason to wait, never authority to accept into the browser's field.
        let bridge = owner.map {
            frozen.bundleIdentifier.hasPrefix($0 + ".app.") && BrowserAppDetector.isChromiumBrowser(bundleIdentifier: $0)
        }
        let hostBridge = bridge == true && NSWorkspace.shared.frontmostApplication?.bundleIdentifier == frozen.bundleIdentifier
        if captureOwnsFocus(snapshot, windows: windows, host: frozen.bundleIdentifier) {
            rememberScreenCapture()
            return true
        }
        guard pinyinState.sawScreenCapture, originalHost || hostBridge else {
            guard pinyinState.restoredBareCaret else { return false }
            if isRestoredPinyinCaret(snapshot, frozen: frozen) { return true }
            endPinyinComposition(reason: "Restored insertion point changed")
            return false
        }
        if hostBridge || snapshot.context == nil {
            waitForScreenshotEditor()
            return true
        }
        guard let raw = snapshot.context, currentDisabledReason(focusSnapshot: snapshot) == nil,
              sameEditorAfterScreenshot(raw, frozen: frozen), raw.trailingText == frozen.trailingText else {
            endPinyinComposition(reason: "Different editor or suffix after screenshot")
            return false
        }
        let bare = raw.precedingText == frozen.precedingText && raw.selection == frozen.selection && !raw.hasHostMarkedText
        let echo = pinyinState.composition.visibleSpelling(in: raw.precedingText, after: frozen.precedingText, candidateVisible: true)
        guard bare || echo != nil else {
            return resumeEditedPinyin(in: raw, frozen: frozen)
        }
        pinyinState.waitForEditor?.cancel()
        pinyinState.waitForEditor = nil
        let dialog = pinyinCandidateWindowVisible()
        if pinyinState.returnedEditor == nil || pinyinState.restoredBareCaret != (bare && dialog == false) {
            CotabbyLogger.suggestion.info("Pinyin screenshot return: bare=\(bare) dialog=\(String(describing: dialog))")
        }
        pinyinState.returnedEditor = raw
        pinyinState.restoredBareCaret = bare && dialog == false
        pinyinState.verifyPointerLocation = false
        // Keep watching for the delayed focus transfer while the screenshot UI finishes.
        // After its windows close the verified new epoch suffices for normal reconciliation.
        if windows.visible.isEmpty && (pinyinState.restoredBareCaret || dialog == true) {
            pinyinState.sawScreenCapture = false
        }
        return true
    }

    /// The IME can keep a shortened spelling across the handoff. Reuse the known
    /// insertion point and prompt; freezing a fresh prompt here could absorb its first key.
    private func resumeEditedPinyin(in raw: FocusedInputSnapshot, frozen: FocusedInputContext) -> Bool {
        guard raw.isWebContentField, let scheme = settingsSnapshot.pinyinSuggestions.scheme, pinyinInputSourceProvider(),
              pinyinCandidateWindowVisible() == true,
              raw.selection.location - frozen.selection.location == raw.precedingText.utf16.count - frozen.precedingText.utf16.count,
              let edited = pinyinState.composition.editedPreedit(in: raw.precedingText, after: frozen.precedingText) else {
            endPinyinComposition(reason: "Field changed during screenshot")
            return false
        }
        withdrawPinyinOffer(reason: "Spelling changed during screenshot")
        pinyinState.waitForEditor?.cancel()
        pinyinState.waitForEditor = nil
        pinyinState.composition = edited
        pinyinState.returnedEditor = raw
        pinyinState.restoredBareCaret = false
        pinyinState.sawScreenCapture = false
        pinyinState.verifyPointerLocation = false
        refreshPinyinOffer(scheme: scheme)
        return true
    }

    private func sameEditorAfterScreenshot(_ raw: FocusedInputSnapshot, frozen: FocusedInputContext) -> Bool {
        guard !raw.isSecure, raw.selection.length == 0, raw.processIdentifier == frozen.processIdentifier,
              raw.bundleIdentifier == frozen.bundleIdentifier, raw.elementIdentifier == frozen.elementIdentifier,
              raw.role == frozen.role, raw.subrole == frozen.subrole, raw.focusedURLString == frozen.focusedURLString else { return false }
        // The URL already names the web surface. Notes can name its document from the composed first line.
        return frozen.focusedURLString != nil || raw.windowTitle == frozen.windowTitle
            || (raw.bundleIdentifier == "com.apple.Notes" && isPinyinField(raw, frozen: frozen))
    }

    func rememberScreenCapture() {
        if !pinyinState.sawScreenCapture {
            CotabbyLogger.suggestion.info("Pinyin card held during screenshot")
            // An answer finishing against the picker's AX field must not replace the card in the picture.
            pinyinState.generation &+= 1
            pinyinState.search?.cancel()
            pinyinState.pending = nil
            pinyinState.sawScreenCapture = true
        }
        pinyinState.verifyPointerLocation = false
    }

    private func waitForScreenshotEditor() {
        guard pinyinState.waitForEditor == nil else { return }
        let generation = pinyinState.generation
        pinyinState.waitForEditor = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.pinyinAcceptConfirmationTimeout * 1_000_000_000))
            guard let self, !Task.isCancelled, self.pinyinState.generation == generation else { return }
            self.focusModel.refreshNow()
            guard self.pinyinState.generation == generation else { return }
            self.pinyinState.waitForEditor = nil
            let snapshot = self.focusModel.snapshot
            guard !Task.isCancelled, self.pinyinState.generation == generation, self.pinyinState.sawScreenCapture else { return }
            if self.pinyinScreenshotWindows().visible.isEmpty {
                // A refresh need not emit a new snapshot when AX is still empty.
                guard let frozen = self.pinyinState.frozenContext, let raw = snapshot.context,
                      self.sameEditorAfterScreenshot(raw, frozen: frozen) else {
                    self.endPinyinComposition(reason: "Editor did not return after screenshot")
                    return
                }
                _ = self.holdsPinyinForScreenCapture(snapshot)
            } else {
                self.waitForScreenshotEditor()
            }
        }
    }

    func isRestoredPinyinCaret(_ snapshot: FocusSnapshot, frozen: FocusedInputContext) -> Bool {
        guard pinyinState.restoredBareCaret, pinyinInputSourceProvider(), currentDisabledReason(focusSnapshot: snapshot) == nil,
              let raw = snapshot.context, sameEditorAfterScreenshot(raw, frozen: frozen), !raw.hasHostMarkedText,
              raw.focusChangeSequence == pinyinState.returnedEditor?.focusChangeSequence,
              raw.selection == frozen.selection, raw.precedingText == frozen.precedingText, raw.trailingText == frozen.trailingText
        else { return false }
        let windows = pinyinScreenshotWindows()
        return windows.selection.isEmpty && !captureOwnsFocus(snapshot, windows: windows, host: frozen.bundleIdentifier)
            && pinyinCandidateWindowVisible() == false
    }
}
