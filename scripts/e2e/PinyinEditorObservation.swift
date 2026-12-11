import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Independent readback of the actual editor and native candidate dialog. The same assertions
/// run for a person typing and for the optional native driver bound to a designated empty field.
@MainActor
enum PinyinEditorObservation {
    static let samplePrefix = ProcessInfo.processInfo.environment["PINYIN_PROBE_PREFIX"] ?? PinyinCardCheck.prefill
    static let sampleKeys = ProcessInfo.processInfo.environment["PINYIN_PROBE_KEYS"] ?? "uiui"

    private struct Result: Codable {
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
                  !sampleKeys.isEmpty, sampleKeys.allSatisfy({ $0.isASCII && $0.isLowercase || $0 == ";" }) else {
                throw GhostE2EError.setup("The fixture needs single-line seed text and physical Shuangpin keys.")
            }
            if env["PINYIN_DRIVE_EMPTY_FIELD"] == "1" {
                guard let address = env["PINYIN_SCRATCH_URL"], let url = URL(string: address),
                      let hint = env["PINYIN_SCRATCH_HINT"], !hint.isEmpty else {
                    throw GhostE2EError.setup("A scratch URL and specific composer placeholder are required.")
                }
                keys = try await PinyinEditorKeys.focus(host: host, url: url, hint: hint)
                try await keys?.begin()
            }
            try await observe(host: host, title: window, target: target, keys: keys, result: &result)
        } catch {
            result.detail = String(describing: error)
        }
        if let keys {
            do {
                try await keys.cleanUp(card: result.card, freshCommit: result.afterFreshCommit)
                result.scratchCleared = true
            } catch {
                result.passed = false
                result.scratchCleared = false
                result.detail += " Cleanup: " + String(describing: error)
            }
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
            let mark = markedRange(field)
            let dialog = candidateDialog()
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
                guard dialog == true, let offer = PinyinCardCheck.visibleOffer(in: app, pid: overlay.processIdentifier),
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
        throw GhostE2EError.setup("Timed out. " + result.detail)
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

    private static func candidateDialog() -> Bool? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let prop = TISGetInputSourceProperty(source, kTISPropertyBundleID) else { return nil }
        let bundle = Unmanaged<CFString>.fromOpaque(prop).takeUnretainedValue() as String
        guard let ime = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first,
              let windows = attribute(kAXWindowsAttribute, AXUIElementCreateApplication(ime.processIdentifier)) as? [AXUIElement] else { return nil }
        let roles = windows.map { attribute(kAXSubroleAttribute, $0) as? String }
        return roles.contains(kAXSystemDialogSubrole as String) ? true : (roles.contains(nil) ? nil : false)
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
