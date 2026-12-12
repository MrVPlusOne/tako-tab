import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Independent readback of the actual editor and native candidate dialog. The same assertions
/// run for a person typing and for the optional native driver bound to a designated empty field.
@MainActor
enum PinyinEditorObservation {
    static let samplePrefix = ProcessInfo.processInfo.environment["PINYIN_PROBE_PREFIX"] ?? PinyinCardCheck.prefill
    static let sampleKeys = ProcessInfo.processInfo.environment["PINYIN_PROBE_KEYS"] ?? "uiui"

    /// Only read text from the verified scratch field. The independent AX and input-source
    /// observations explain which condition blocked a key without inferring it from a timeout.
    struct Sample: Codable, Equatable {
        var stage: String
        var field: String
        var role: String?
        var axCharacterCount: Int?
        var axRangeText: String?
        var selectedRange: String
        var markedRange: String
        var inputSource: String?
        var inputMode: String?
        var frontmostBundle: String?
        var candidateDialog: String
        var card: String?
        var underline: String?
    }

    private struct Result: Codable {
        var observations: [Sample] = []
        mutating func updatePreflight(_ message: String, alongside readyFile: URL?) throws {
            guard message != preflight else { return }
            preflight = message
            if let file = readyFile?.deletingLastPathComponent().appendingPathComponent("preflight-status") {
                try message.write(to: file, atomically: true, encoding: .utf8)
            }
        }

        var verifiedEditorHost: String?
        var preflight: String?
        var frontmostAtExit: String?
        var originalInputSource: String?
        var inputSourceBeforeCleanup: String?
        var inputSourceRestored: Bool?
        var inputSourceAtExit: String?
        var inputModeAtExit: String?
        var languageSetup: String?
        var languageShiftRestored: Bool?
        var passed = false
        var before: String?
        var card: String?
        var firstUnit: String?
        var markedBefore: String?
        var markedAfter: String?
        var candidateDialogAfter: Bool?
        var after: String?
        var underlinedAfter: Bool?
        var freshCandidateCommitted = false
        var afterFreshCommit: String?
        var scratchCleared: Bool?
        var survivedScreenshotSelection: Bool?
        var sawScreenshotPicker: Bool?
        var sawScreenshotAccessory: Bool?
        var cardWindowID: CGWindowID?
        var sawScreenshotSelectionPress: Bool?
        var expectedConversionMatched: Bool?
        var detail = "Waiting for the scratch composition."
    }

    static func record(host: String, window: String, target: String, output: String) async {
        var result = Result()
        var keys: PinyinEditorKeys?
        var originalSource: TISInputSource?
        do {
            let env = ProcessInfo.processInfo.environment
            guard !samplePrefix.isEmpty, samplePrefix.rangeOfCharacter(from: .controlCharacters) == nil,
                  sampleKeys.count >= 2, sampleKeys.allSatisfy({ $0.isASCII && $0.isLowercase || $0 == ";" }) else {
                throw GhostE2EError.setup("The fixture needs single-line seed text and at least two physical Shuangpin keys.")
            }
            if env["PINYIN_DRIVE_EMPTY_FIELD"] == "1" {
                guard let address = env["PINYIN_SCRATCH_URL"], let url = URL(string: address),
                      let hint = env["PINYIN_SCRATCH_HINT"], !hint.isEmpty else {
                    throw GhostE2EError.setup("A scratch URL and specific composer placeholder are required.")
                }
                guard let original = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
                      let id = PinyinEditorKeys.identifier(original) else { throw GhostE2EError.setup("Cannot save the original input source.") }
                originalSource = original
                result.originalInputSource = id
                keys = try await PinyinEditorKeys.focus(host: host, url: url, hint: hint)
                if let driver = keys {
                    try await driver.begin { stage in
                        result.observations.append(try sample(stage: stage, field: driver.field, value: driver.value(), offer: nil))
                    }
                }
            }
            try await observe(host: host, title: window, target: target, keys: keys, result: &result)
        } catch {
            result.passed = false
            result.detail = String(describing: error)
        }
        // Preserve the pre-cleanup state; cleanup intentionally empties the field and restores the layout.
        result.frontmostAtExit = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        result.inputSourceBeforeCleanup = sourceProperty(kTISPropertyInputSourceID)
        if let keys {
            if !result.passed, let value = try? keys.value() {
                let overlay = NSRunningApplication.runningApplications(withBundleIdentifier: target).first
                let offer = overlay.flatMap { PinyinCardCheck.visibleOffer(in: AXUIElementCreateApplication($0.processIdentifier),
                                                                           pid: $0.processIdentifier) }
                result.observations.append(sample(stage: "Before cleanup", field: keys.field, value: value, offer: offer))
            }
            do {
                try await keys.cleanUp(card: result.card, freshCommit: result.afterFreshCommit)
                result.scratchCleared = true
            } catch {
                result.passed = false
                result.scratchCleared = (try? keys.value()) == ""
                result.detail += " Cleanup: " + String(describing: error)
            }
            result.languageSetup = keys.languageSetup
            result.languageShiftRestored = keys.languageShiftRestored
        }
        // A failed editor cleanup, a source change, or loss of focus must still restore the
        // source saved before Chrome activation. No editor access is required for this step.
        if let originalSource {
            do {
                // Even a cancelled observation must carry out the source rollback.
                _ = try await Task { @MainActor in try await PinyinEditorKeys.selectAndVerify(originalSource) }.value
                result.inputSourceRestored = true
            } catch {
                result.passed = false
                result.inputSourceRestored = false
                result.detail += " Source restoration: " + String(describing: error)
            }
        }
        result.inputSourceAtExit = sourceProperty(kTISPropertyInputSourceID)
        result.inputModeAtExit = sourceProperty(kTISPropertyInputModeID)
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(result).write(to: URL(fileURLWithPath: output), options: .atomic)
        } catch {
            FileHandle.standardError.write(Data("Could not write observation: \(error)\n".utf8))
        }
    }

    private static func observe(host: String, title: String, target: String, keys: PinyinEditorKeys?, result: inout Result) async throws {
        guard !title.isEmpty, AXIsProcessTrusted(),
              let overlay = NSRunningApplication.runningApplications(withBundleIdentifier: target).first else {
            throw GhostE2EError.setup("The observer needs Accessibility and a running autocomplete app.")
        }
        let app = AXUIElementCreateApplication(overlay.processIdentifier)
        var prefix = samplePrefix
        var observed: AXUIElement?
        var expected: String?
        var settled: Date?
        let env = ProcessInfo.processInfo.environment
        let passiveURL = env["PINYIN_SCRATCH_URL"].flatMap(URL.init(string:))
        let requiredSource = env["PINYIN_REQUIRED_SOURCE"]
        let webApp = env["PINYIN_OBSERVATION_WEB_APP"]
        let readyFile = env["PINYIN_READY_FILE"].map { URL(fileURLWithPath: $0) }
        let screenshotOnly = keys == nil && env["PINYIN_SCREENSHOT_ONLY"] == "1"
        let checkPhysicalScreenshot = keys == nil && (env["PINYIN_CHECK_CAPTURE"] == "1" || screenshotOnly)
        var returningSince: Date?
        let checkPhysicalClear = keys == nil && env["PINYIN_VERIFY_MANUAL_CLEAR"] == "1"
        var capture = PassiveCapture()
        var sawFreshKeys = false
        var freshRequested = false
        var spacePosted = false
        // Give the person time to reach the intended document. Their timed composition
        // check starts when its focused editor and input source can actually be verified.
        var deadline = Date().addingTimeInterval(keys == nil ? 300 : 15)
        while Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
            let field: AXUIElement
            let value: String
            if let keys {
                field = keys.field
                value = try keys.value()
            } else {
                let front = NSWorkspace.shared.frontmostApplication
                let permitted = PinyinKeyboardPreflight.permitsFrontmost(front?.bundleIdentifier, browser: host,
                                                                         webApp: webApp, hasScratchURL: passiveURL != nil)
                if checkPhysicalScreenshot, let before = result.before, let card = result.card, settled == nil {
                    let windows = SystemScreenshotWindows.current()
                    let selecting = !windows.selection.isEmpty
                    if selecting || (screenshotOnly && capture.awaitingEditor && !windows.visible.isEmpty) {
                        let same = PinyinCardCheck.visibleOffer(in: app, pid: overlay.processIdentifier)
                        // AX labels can be temporarily unreadable as the system tool takes
                        // focus. WindowServer still knows if the exact panel is onscreen.
                        let cardIntact = same.map {
                            $0.chunk + $0.tail == card && $0.chunk == result.firstUnit
                                && (!screenshotOnly || $0.windowID == result.cardWindowID)
                        } ?? (screenshotOnly && result.cardWindowID.map { PinyinCardCheck.overlayWindows(pid: overlay.processIdentifier)[$0] != nil } == true)
                        if selecting {
                            let candidates = candidateDialog(bundle: "com.tencent.inputmethod.wetype")
                            capture.observePicker(intact: cardIntact && (screenshotOnly || candidates == true),
                                                  pressed: CGEventSource.buttonState(.combinedSessionState, button: .left))
                            result.sawScreenshotPicker = true
                            result.sawScreenshotSelectionPress = capture.sawPress
                        } else {
                            capture.observeAccessory(cardIntact: cardIntact)
                            result.sawScreenshotAccessory = true
                        }
                        returningSince = nil
                        continue
                    }
                    if screenshotOnly && !capture.awaitingEditor && (front?.bundleIdentifier == SystemScreenshotWindows.bundleID || !windows.visible.isEmpty) {
                        continue
                    }
                    if screenshotOnly && capture.awaitingEditor, returningSince == nil { returningSince = Date() }
                    if capture.awaitingEditor, let observed, permitted, let front,
                       let stillFocused = passiveFocus(in: front, window: title, url: passiveURL).field, CFEqual(stillFocused, observed) {
                        let same = PinyinCardCheck.visibleOffer(in: app, pid: overlay.processIdentifier)
                        let text = editorText(stillFocused)
                        let cardIntact = same.map {
                            $0.chunk + $0.tail == card && $0.chunk == result.firstUnit
                                && $0.underline == $0.chunk.trimmingCharacters(in: .whitespaces)
                                && (!screenshotOnly || $0.windowID == result.cardWindowID)
                        } == true
                        let intact = cardIntact && (text == before || (screenshotOnly && text == prefix))
                            && (screenshotOnly || candidateDialog() == true)
                        if screenshotOnly {
                            guard let returningSince, Date().timeIntervalSince(returningSince) >= 0.35 else { continue }
                            result.after = text
                            result.candidateDialogAfter = candidateDialog()
                            result.survivedScreenshotSelection = capture.returnedToEditor(intact: intact)
                            result.passed = result.survivedScreenshotSelection == true
                            result.detail = result.passed ? "The same underlined card survived the selection and returned editor focus."
                                : "Could not verify the same card throughout capture and after the return to the original caret."
                            return
                        }
                        result.survivedScreenshotSelection = intact ? capture.returnedToEditor(intact: true) : false
                    }
                    if screenshotOnly, let returningSince {
                        if Date().timeIntervalSince(returningSince) < 3 { continue }
                        throw GhostE2EError.setup("Screenshot closed but the original scratch editor did not regain a verified focus.")
                    }
                }
                let focus = permitted ? front.map { passiveFocus(in: $0, window: title, url: passiveURL) } : nil
                guard let front, let focused = focus?.field else {
                    try result.updatePreflight(focus?.status ?? "Waiting for the designated browser or installed web app.", alongside: readyFile)
                    if observed != nil { throw GhostE2EError.focusLost }
                    continue
                }
                field = focused
                if let observed, !CFEqual(observed, field) { throw GhostE2EError.focusLost }
                guard let text = editorText(field) else { continue }
                value = text
                if result.verifiedEditorHost == nil {
                    if let requiredSource, sourceProperty(kTISPropertyInputSourceID) != requiredSource {
                        try result.updatePreflight("The scratch field is focused; waiting for the required input source.", alongside: readyFile)
                        continue
                    }
                    if screenshotOnly { prefix = text }
                    guard screenshotOnly || text.isEmpty || prefix.hasPrefix(text) || text.hasPrefix(prefix) else {
                        try result.updatePreflight("The scratch field contains another draft.", alongside: readyFile)
                        continue
                    }
                    result.verifiedEditorHost = front.bundleIdentifier
                    let status = screenshotOnly ? "Verified scratch editor and input source for one screenshot."
                        : text.isEmpty ? "Verified empty scratch and input source." : "Verified scratch fixture in progress."
                    try result.updatePreflight(status, alongside: readyFile)
                    if let readyFile {
                        let ready = [result.preflight ?? "", front.bundleIdentifier ?? "", sourceProperty(kTISPropertyInputSourceID) ?? ""]
                        try ready.joined(separator: "\n").write(to: readyFile, atomically: true, encoding: .utf8)
                    }
                    deadline = Date().addingTimeInterval(180)
                }
            }
            if checkPhysicalClear && result.freshCandidateCommitted {
                if value.isEmpty {
                    result.scratchCleared = true
                    result.detail += " The scratch was cleared."
                    return
                }
                continue
            }
            let offer = PinyinCardCheck.visibleOffer(in: app, pid: overlay.processIdentifier)
            let mark = markedRange(field)
            let dialog = candidateDialog()
            if screenshotOnly {
                // The actual card just before capture is the one that must survive. No
                // Tab, second composition or deletion is part of this physical check.
                if !capture.awaitingEditor, dialog == true, let offer, let underline = offer.underline,
                   underline == offer.chunk.trimmingCharacters(in: .whitespaces), !underline.isEmpty,
                   requiredSource == nil || requiredSource == sourceProperty(kTISPropertyInputSourceID) {
                    observed = field
                    expected = offer.chunk
                    result.before = value
                    result.card = offer.chunk + offer.tail
                    result.firstUnit = offer.chunk
                    result.cardWindowID = offer.windowID
                    result.detail = "Card visible; waiting for the physical region screenshot."
                } else if !capture.awaitingEditor {
                    if dialog == false && offer == nil { prefix = value }
                    expected = nil
                    observed = nil
                }
                continue
            }
            // Passive observation waits for the specified fixture before retaining any field text.
            if keys != nil || observed != nil || value.hasPrefix(prefix) {
                let observation = sample(stage: freshRequested ? "Fresh composition" : expected == nil ? "Waiting for card" : "After Tab",
                                         field: field, value: value, offer: offer, mark: mark, dialog: dialog)
                if observation != result.observations.last { result.observations.append(observation) }
            }
            if let expected {
                if settled == nil, value != result.before {
                    result.after = value
                    result.markedAfter = mark
                    result.candidateDialogAfter = dialog
                }
                if value == expected, dialog == false, !mark.hasPrefix("nonempty") {
                    result.markedAfter = mark
                    result.after = expected
                    result.candidateDialogAfter = dialog
                    if let unit = result.firstUnit {
                        result.underlinedAfter = underlined(unit, after: prefix, in: field)
                        if result.underlinedAfter == true {
                            throw GhostE2EError.setup("The inserted unit still has an underline in the host.")
                        }
                    }
                    if settled == nil { settled = Date() }
                    result.detail = "The exact unit appeared once and the candidate dialog closed. Waiting for fresh ni + Space."
                    if let keys, let settled, !freshRequested, Date().timeIntervalSince(settled) >= 0.35 {
                        freshRequested = true
                        try await keys.nextSpelling()
                    }
                } else if let settled, Date().timeIntervalSince(settled) >= 0.3 {
                    if value == expected + "ni", dialog == true,
                       requiredSource == nil || requiredSource == sourceProperty(kTISPropertyInputSourceID) {
                        sawFreshKeys = true
                        if let keys, !spacePosted {
                            spacePosted = true
                            try await keys.space()
                        }
                    }
                    if sawFreshKeys, value.hasPrefix(expected), dialog == false, !mark.hasPrefix("nonempty") {
                        let added = value.dropFirst(expected.count)
                        if added.count == 1, added.unicodeScalars.contains(where: { $0.properties.isIdeographic }) {
                            result.afterFreshCommit = value
                            result.freshCandidateCommitted = true
                            result.passed = result.expectedConversionMatched != false
                                && (!checkPhysicalScreenshot || result.survivedScreenshotSelection == true)
                            result.detail = "Exact first unit once. A fresh ni composition committed one Chinese character with Space."
                            if result.expectedConversionMatched == false { result.detail += " The card differed from the expected conversion." }
                            if checkPhysicalScreenshot, result.survivedScreenshotSelection != true {
                                result.detail += " The physical screenshot selection was not verified."
                            }
                            if checkPhysicalClear { result.scratchCleared = false; continue }
                            return
                        }
                    }
                }
            } else if value.hasPrefix(prefix), value.dropFirst(prefix.count).filter({ $0 != "'" && $0 != "’" }) == sampleKeys {
                guard requiredSource == nil || requiredSource == sourceProperty(kTISPropertyInputSourceID),
                      dialog == true, let offer,
                      let underline = offer.underline, underline == String(offer.chunk.reversed().drop(while: \.isWhitespace).reversed()) else { continue }
                observed = field
                expected = prefix + offer.chunk
                result.before = value
                if checkPhysicalScreenshot {
                    result.sawScreenshotPicker = false
                    result.sawScreenshotSelectionPress = false
                }
                result.card = offer.chunk + offer.tail
                result.firstUnit = offer.chunk
                if let wanted = ProcessInfo.processInfo.environment["PINYIN_EXPECTED_READING"], !wanted.isEmpty {
                    result.expectedConversionMatched = offer.chunk.hasPrefix(wanted)
                }
                result.markedBefore = mark
                result.detail = "Read the visible underlined unit. Waiting for the first Tab and a closed candidate dialog."
                if let keys, ProcessInfo.processInfo.environment["PINYIN_CHECK_CAPTURE"] == "1" {
                    result.survivedScreenshotSelection = false
                    try await keys.checkScreenshotSelection {
                        let same = PinyinCardCheck.visibleOffer(in: app, pid: overlay.processIdentifier)
                        return same?.chunk == offer.chunk && same?.tail == offer.tail && candidateDialog() == true
                    }
                    result.survivedScreenshotSelection = true
                }
                // Never send a bare Tab to an editor without a live, independently read card.
                try await keys?.tab()
            }
        }
        let last = result.observations.last
        if expected == nil, let last {
            result.detail = waitingReason(last, prefix: prefix, keys: sampleKeys)
        }
        if keys == nil, result.verifiedEditorHost == nil, let preflight = result.preflight { result.detail = preflight }
        throw GhostE2EError.setup("Timed out. " + result.detail)
    }

    struct PassiveCapture {
        private(set) var awaitingEditor = false
        private(set) var sawPress = false
        private var stayedVisible = true

        mutating func observePicker(intact: Bool, pressed: Bool) {
            awaitingEditor = true
            sawPress = sawPress || pressed
            stayedVisible = stayedVisible && intact
        }

        mutating func observeAccessory(cardIntact: Bool) {
            stayedVisible = stayedVisible && cardIntact
        }

        mutating func returnedToEditor(intact: Bool) -> Bool {
            awaitingEditor = false
            return sawPress && stayedVisible && intact
        }
    }

    static func waitingReason(_ last: Sample, prefix: String, keys: String) -> String {
        guard last.field.hasPrefix(prefix) else { return "The editor did not hold the seed text." }
        let spelling = last.field.dropFirst(prefix.count).filter { $0 != "'" && $0 != "’" }
        guard spelling == keys else { return "The editor did not expose the expected spelling." }
        guard last.candidateDialog == "open" else { return "The spelling reached the editor; the candidate dialog was " + last.candidateDialog + "." }
        guard last.card != nil else { return "The spelling and candidate dialog were present; no readable card appeared." }
        return "The card was readable, but the underline did not identify its first Tab unit."
    }

    private typealias Offer = PinyinCardCheck.VisibleOffer

    private static func sample(stage: String, field: AXUIElement, value: String, offer: Offer?) -> Sample {
        sample(stage: stage, field: field, value: value, offer: offer, mark: markedRange(field), dialog: candidateDialog())
    }

    private static func sample(stage: String, field: AXUIElement, value: String, offer: Offer?, mark: String, dialog: Bool?) -> Sample {
        var span = CFRange(location: 0, length: 0)
        let raw = attribute(kAXSelectedTextRangeAttribute, field)
        var selected = "unreported"
        if let raw, CFGetTypeID(raw) == AXValueGetTypeID(), AXValueGetValue(raw as! AXValue, .cfRange, &span) {
            selected = "location=\(span.location) length=\(span.length)"
        }
        // The app normally reads AXStringForRange. Chrome can publish it and AXValue
        // separately; retaining both on the small scratch field exposes that disagreement.
        let count = (attribute(kAXNumberOfCharactersAttribute, field) as? NSNumber)?.intValue
        var spanToRead = CFRange(location: 0, length: min(value.utf16.count, 256))
        var reply: CFTypeRef?
        var rangeText: String?
        if let parameter = AXValueCreate(.cfRange, &spanToRead),
           AXUIElementCopyParameterizedAttributeValue(field, kAXStringForRangeParameterizedAttribute as CFString, parameter, &reply) == .success {
            rangeText = reply as? String
        }
        return Sample(stage: stage, field: value, role: textAttribute(kAXRoleAttribute, field), axCharacterCount: count,
                      axRangeText: rangeText, selectedRange: selected,
                      markedRange: mark, inputSource: sourceProperty(kTISPropertyInputSourceID), inputMode: sourceProperty(kTISPropertyInputModeID),
                      frontmostBundle: NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                      candidateDialog: dialog.map { $0 ? "open" : "closed" } ?? "unreported",
                      card: offer.map { $0.chunk + $0.tail }, underline: offer?.underline)
    }

    private static func sourceProperty(_ key: CFString) -> String? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let prop = TISGetInputSourceProperty(source, key) else { return nil }
        return Unmanaged<CFString>.fromOpaque(prop).takeUnretainedValue() as String
    }

    /// Check the approved window and role before reading a value. Never traverse another tab or
    /// the editor's siblings. After acquiring the scratch field its AX identity is pinned.
    static func passiveFocus(in front: NSRunningApplication, window title: String, url: URL?) -> (field: AXUIElement?, status: String) {
        var failure = "The designated app has no focused textarea."
        let app = AXUIElementCreateApplication(front.processIdentifier)
        let system = AXUIElementCreateSystemWide()
        // The installed app may own the window while its host browser serves the
        // textarea. Use actual focused elements, never another window's editor.
        for root in [app, system] {
            guard let field = element(attribute(kAXFocusedUIElementAttribute, root)) else { continue }
            var owner: pid_t = 0
            guard AXUIElementGetPid(field, &owner) == .success,
                  HitTestOwnershipPolicy.belongsToFrontmostApplication(
                    elementPID: owner, elementBundleIdentifier: NSRunningApplication(processIdentifier: owner)?.bundleIdentifier,
                    frontmostPID: front.processIdentifier, frontmostBundleIdentifier: front.bundleIdentifier
                  ), attribute(kAXRoleAttribute, field) as? String == kAXTextAreaRole as String,
                  attribute(kAXSubroleAttribute, field) as? String != kAXSecureTextFieldSubrole as String else { continue }
            failure = "Found the focused textarea; waiting for its window."
            guard let win = element(attribute(kAXWindowAttribute, field)) ?? element(attribute(kAXFocusedWindowAttribute, app)) else { continue }
            if let url {
                failure = "The focused textarea has not exposed the designated scratch URL."
                guard PinyinEditorKeys.field(field, in: win, belongsTo: url) else { continue }
            } else {
                failure = "The focused textarea is in a different window."
                guard let actual = attribute(kAXTitleAttribute, win) as? String, actual.localizedCaseInsensitiveContains(title) else { continue }
            }
            return (field, "Verified focused scratch textarea.")
        }
        return (nil, failure)
    }

    /// Chrome can expose an empty web editor's placeholder as its AXValue. Keep this read
    /// identical when binding the scratch, checking typed text and deciding to stop Backspace.
    /// No whitespace is trimmed from document text, including a real unsent draft.
    static func editorText(_ element: AXUIElement) -> String? {
        let raw = textAttribute(kAXValueAttribute, element)
        let count = (attribute(kAXNumberOfCharactersAttribute, element) as? NSNumber)?.intValue
        let actualHint = textAttribute(kAXPlaceholderValueAttribute, element)
        let hints = (actualHint.map { [$0] } ?? []) + declaredPlaceholders
        if count == 0, let raw, !raw.isEmpty, logicalText(value: raw, characterCount: nil, placeholders: hints) != "",
           hasReadableFirstCharacter(element) {
            // Inconsistent AX publishes must not turn a readable, non-placeholder draft into
            // permission to type. An unavailable substring is normal for an empty document.
            return raw
        }
        return logicalText(value: raw, characterCount: count, placeholders: hints)
    }

    private static func hasReadableFirstCharacter(_ field: AXUIElement) -> Bool {
        var span = CFRange(location: 0, length: 1)
        guard let range = AXValueCreate(.cfRange, &span) else { return false }
        var result: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(field, kAXStringForRangeParameterizedAttribute as CFString,
                range, &result) == .success, let first = result as? String else { return false }
        return !first.isEmpty
    }

    private static let declaredPlaceholders = (ProcessInfo.processInfo.environment["PINYIN_SCRATCH_PLACEHOLDERS"] ?? "")
        .split(separator: "\n").map(String.init)

    static func logicalText(value: String?, characterCount: Int?, placeholders: [String]) -> String? {
        if characterCount == 0 { return "" }
        guard let value else { return nil }
        for hint in placeholders where !hint.isEmpty {
            // A contenteditable can include its final paragraph break in the displayed placeholder.
            if value == hint || value == hint + "\n" || value == hint + "\r\n" || value == hint + "\u{2029}" { return "" }
        }
        return value
    }

    static func textAttribute(_ name: String, _ element: AXUIElement) -> String? {
        guard let value = attribute(name, element) else { return nil }
        return (value as? String) ?? (value as? NSAttributedString)?.string
    }

    static func element(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    static func attribute(_ name: String, _ element: AXUIElement) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
    }

    /// Chromium may omit the marked range even while the IME is active. Preserve "unreported"
    /// separately from empty and require the independent IME window and next-composition checks.
    private static func markedRange(_ field: AXUIElement) -> String {
        guard let value = attribute("AXTextInputMarkedRange", field) else { return "unreported" }
        var span = CFRange(location: 0, length: 0)
        if CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetValue(value as! AXValue, .cfRange, &span) {
            return span.length > 0 ? "nonempty location=\(span.location) length=\(span.length)" : "empty"
        }
        var text: CFTypeRef?
        if AXUIElementCopyParameterizedAttributeValue(field, "AXStringForTextMarkerRange" as CFString, value, &text) == .success,
           let text = text as? String { return text.isEmpty ? "empty" : "nonempty" }
        return "unreported"
    }

    static func candidateDialog(bundle supplied: String? = nil) -> Bool? {
        guard let bundle = supplied ?? sourceProperty(kTISPropertyBundleID) else { return nil }
        let processes = NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
        guard !processes.isEmpty else { return nil }
        let states = processes.map { ime -> Bool? in
            guard let windows = attribute(kAXWindowsAttribute, AXUIElementCreateApplication(ime.processIdentifier)) as? [AXUIElement] else { return nil }
            let roles = windows.map { attribute(kAXSubroleAttribute, $0) as? String }
            return roles.contains(kAXSystemDialogSubrole as String) ? true : (roles.contains(nil) ? nil : false)
        }
        return states.contains(true) ? true : (states.contains(nil) ? nil : false)
    }

    private static func underlined(_ unit: String, after prefix: String, in field: AXUIElement) -> Bool? {
        var range = CFRange(location: prefix.utf16.count, length: unit.utf16.count)
        guard let parameter = AXValueCreate(.cfRange, &range) else { return nil }
        var result: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(field, kAXAttributedStringForRangeParameterizedAttribute as CFString,
                parameter, &result) == .success, let styled = result as? NSAttributedString, styled.string == unit else { return nil }
        var found = false
        styled.enumerateAttributes(in: NSRange(location: 0, length: styled.length)) { attributes, _, _ in
            let key = NSAttributedString.Key(kAXUnderlineTextAttribute.takeUnretainedValue() as String)
            if let style = (attributes[key] ?? attributes[.underlineStyle]) as? NSNumber, style.intValue != 0 { found = true }
        }
        return found
    }
}
