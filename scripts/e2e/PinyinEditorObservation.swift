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
        var frontmostAtExit: String?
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
        var expectedConversionMatched: Bool?
        var detail = "Waiting for the scratch composition."
    }

    static func record(host: String, window: String, target: String, output: String) async {
        var result = Result()
        var keys: PinyinEditorKeys?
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
                keys = try await PinyinEditorKeys.focus(host: host, url: url, hint: hint)
                if let driver = keys {
                    try await driver.begin { stage in
                        result.observations.append(try sample(stage: stage, field: driver.field, value: driver.value(), offer: nil))
                    }
                }
            }
            try await observe(host: host, title: window, target: target, keys: keys, result: &result)
        } catch {
            result.detail = String(describing: error)
        }
        // Preserve the pre-cleanup state; cleanup intentionally empties the field and restores the layout.
        result.frontmostAtExit = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        result.inputSourceAtExit = sourceProperty(kTISPropertyInputSourceID)
        result.inputModeAtExit = sourceProperty(kTISPropertyInputModeID)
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
        let prefix = samplePrefix
        var observed: AXUIElement?
        var expected: String?
        var settled: Date?
        var sawFreshKeys = false
        var freshRequested = false
        var spacePosted = false
        let deadline = Date().addingTimeInterval(keys == nil ? 90 : 15)
        while Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
            let field: AXUIElement
            let value: String
            if let keys {
                field = keys.field
                value = try keys.value()
            } else {
                guard let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier == host,
                      let focused = editableField(in: front.processIdentifier, window: title) else {
                    if observed != nil { throw GhostE2EError.focusLost }
                    continue
                }
                field = focused
                if let observed, !CFEqual(observed, field) { throw GhostE2EError.focusLost }
                guard let text = editorText(field) else { continue }
                value = text
            }
            let offer = PinyinCardCheck.visibleOffer(in: app, pid: overlay.processIdentifier)
            let mark = markedRange(field)
            let dialog = candidateDialog()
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
                    if value == expected + "ni", dialog == true {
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
                            result.detail = result.passed
                                ? "Exact first unit once. A fresh ni composition committed one Chinese character with Space."
                                : "Insertion and fresh composition passed, but the card differed from the expected conversion."
                            return
                        }
                    }
                }
            } else if value.hasPrefix(prefix), value.dropFirst(prefix.count).filter({ $0 != "'" && $0 != "’" }) == sampleKeys {
                guard dialog == true, let offer,
                      let underline = offer.underline, underline == String(offer.chunk.reversed().drop(while: \.isWhitespace).reversed()) else { continue }
                observed = field
                expected = prefix + offer.chunk
                result.before = value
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
        throw GhostE2EError.setup("Timed out. " + result.detail)
    }

    static func waitingReason(_ last: Sample, prefix: String, keys: String) -> String {
        guard last.field.hasPrefix(prefix) else { return "The editor did not hold the seed text." }
        let spelling = last.field.dropFirst(prefix.count).filter { $0 != "'" && $0 != "’" }
        guard spelling == keys else { return "The editor did not expose the expected spelling." }
        guard last.candidateDialog == "open" else { return "The spelling reached the editor; the candidate dialog was " + last.candidateDialog + "." }
        guard last.card != nil else { return "The spelling and candidate dialog were present; no readable card appeared." }
        return "The card was readable, but the underline did not identify its first Tab unit."
    }

    private typealias Offer = (chunk: String, tail: String, underline: String?)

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
    private static func editableField(in pid: pid_t, window title: String) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        guard let win = element(attribute(kAXFocusedWindowAttribute, app)),
              let actual = attribute(kAXTitleAttribute, win) as? String, actual.localizedCaseInsensitiveContains(title),
              let field = element(attribute(kAXFocusedUIElementAttribute, app)),
              let role = attribute(kAXRoleAttribute, field) as? String, role == kAXTextAreaRole as String,
              attribute(kAXSubroleAttribute, field) as? String != kAXSecureTextFieldSubrole as String else { return nil }
        return field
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

    static func candidateDialog() -> Bool? {
        guard let bundle = sourceProperty(kTISPropertyBundleID) else { return nil }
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
