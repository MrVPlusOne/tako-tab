import AppKit

/// The macOS region picker has two lifetimes. Its display-sized selection windows own the
/// keyboard; smaller screenshot windows can still take focus after the image has been copied.
/// The coordinator and the physical check use the same WindowServer facts, without reading pixels.
struct SystemScreenshotWindows {
    static let bundleID = "com.apple.screencaptureui"
    var visible: Set<CGWindowID> = []
    var selection: Set<CGWindowID> = []
    var frontmostBundle: String?

    @MainActor static func current() -> Self {
        let owners = Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map(\.processIdentifier))
        guard !owners.isEmpty, let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                                         .zero) as? [[String: Any]] else { return Self() }
        // A picker can cover only the work area on a display with a menu bar or dock.
        // A floating thumbnail is smaller than the work area and does not own every key.
        let workAreas = NSScreen.screens.compactMap { screen -> CGRect? in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            let display = CGDisplayBounds(id.uint32Value)
            let usable = screen.visibleFrame
            return CGRect(x: display.minX + usable.minX - screen.frame.minX, y: display.minY + screen.frame.maxY - usable.maxY,
                          width: usable.width, height: usable.height)
        }
        var result = Self(frontmostBundle: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        for window in windows {
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, owners.contains(pid),
                  let id = window[kCGWindowNumber as String] as? CGWindowID else { continue }
            result.visible.insert(id)
            guard let rect = window[kCGWindowBounds as String] as? [String: CGFloat],
                  let left = rect["X"], let top = rect["Y"], let width = rect["Width"], let height = rect["Height"] else { continue }
            let bounds = CGRect(x: left, y: top, width: width, height: height).insetBy(dx: -1, dy: -1)
            if workAreas.contains(where: { !$0.isEmpty && bounds.contains($0) }) { result.selection.insert(id) }
        }
        return result
    }
}
