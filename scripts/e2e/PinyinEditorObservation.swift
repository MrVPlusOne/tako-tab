import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Independent readback for a person testing a real editor. It never activates an app, creates a
/// browser, posts input, changes focus or clears a field. Only a matching scratch composition,
/// the visible suggestion, and the outcome of that same field are recorded.
@MainActor
enum PinyinEditorObservation {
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
        var detail = "Waiting for the scratch composition."
    }

    static func record(host: String, window: String, target: String, output: String) async {
        var result = Result()
        do {
            try await observe(host: host, title: window, target: target, result: &result)
        } catch {
            result.detail = String(describing: error)
        }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(result).write(to: URL(fileURLWithPath: output), options: .atomic)
        } catch {
            FileHandle.standardError.write(Data("Could not write observation: \(error)\n".utf8))
        }
    }

    private static func observe(host: String, title: String, target: String, result: inout Result) async throws {
        guard !title.isEmpty, AXIsProcessTrusted(),
              let overlay = NSRunningApplication.runningApplications(withBundleIdentifier: target).first else {
            throw GhostE2EError.setup("The observer needs Accessibility and a running autocomplete app.")
        }
        let app = AXUIElementCreateApplication(overlay.processIdentifier)
        let prefix = PinyinCardCheck.prefill
        var observed: AXUIElement?
        var expected: String?
        var settled: Date?
        var sawFreshKeys = false
        let deadline = Date().addingTimeInterval(90)
        while Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
            guard let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier == host,
                  let field = editableField(in: front.processIdentifier, window: title) else {
                if observed != nil { throw GhostE2EError.focusLost }
                continue
            }
            if let observed, !CFEqual(observed, field) { throw GhostE2EError.focusLost }
            guard let value = attribute(kAXValueAttribute, field) as? String else { continue }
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
                    result.detail = "The exact unit appeared once and the candidate dialog closed. Type ni, pause, then Space."
                } else if let settled, Date().timeIntervalSince(settled) >= 0.3 {
                    if value == expected + "ni", dialog == true { sawFreshKeys = true }
                    if sawFreshKeys, value.hasPrefix(expected), dialog == false, !mark.hasPrefix("nonempty") {
                        let added = value.dropFirst(expected.count)
                        if added.count == 1, added.unicodeScalars.contains(where: { $0.properties.isIdeographic }) {
                            result.freshCandidateCommitted = true
                            result.passed = true
                            result.detail = "Exact first unit once. A fresh ni composition committed one Chinese character with Space."
                            return
                        }
                    }
                }
            } else if value == prefix + "ui'ui" || value == prefix + "ui’ui" || value == prefix + "uiui" {
                guard dialog == true, let offer = PinyinCardCheck.visibleOffer(in: app, pid: overlay.processIdentifier),
                      let underline = offer.underline, underline == String(offer.chunk.reversed().drop(while: \.isWhitespace).reversed()) else { continue }
                observed = field
                expected = prefix + offer.chunk
                result.before = value
                result.card = offer.chunk + offer.tail
                result.firstUnit = offer.chunk
                result.markedBefore = mark
                result.detail = "Read the visible underlined unit. Waiting for the first Tab and a closed candidate dialog."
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

    private static func element(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func attribute(_ name: String, _ element: AXUIElement) -> CFTypeRef? {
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
