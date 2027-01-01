import AppKit
import ApplicationServices

/// The window switcher behind the iPhone app's Windows sheet: lists running apps and their
/// windows through the Accessibility API, and brings one to the front. Window ids are
/// valid until the next list.
final class WindowSwitcher {
    private var windows: [String: (pid: pid_t, element: AXUIElement)] = [:]
    private var iconCache: [String: String] = [:]

    func list() -> [RemoteApp] {
        windows.removeAll()
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let rank = Self.recentOrder()
        var apps: [RemoteApp] = []
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && !app.isTerminated {
            let pid = app.processIdentifier
            var list: [RemoteWindow] = []
            if AXIsProcessTrusted() {
                let axApp = AXUIElementCreateApplication(pid)
                // A hung app must not hold up the whole list.
                AXUIElementSetMessagingTimeout(axApp, 0.25)
                let elements = Self.attribute(axApp, kAXWindowsAttribute) as? [AXUIElement] ?? []
                for (index, element) in elements.enumerated() {
                    AXUIElementSetMessagingTimeout(element, 0.25)
                    // Finder lists the desktop too, as a scroll area.
                    guard Self.attribute(element, kAXRoleAttribute) as? String == kAXWindowRole else { continue }
                    let subrole = Self.attribute(element, kAXSubroleAttribute) as? String
                    // Skip palettes, tooltips and other non-windows.
                    if let subrole, subrole != kAXStandardWindowSubrole, subrole != kAXDialogSubrole { continue }
                    let id = "\(pid):\(index)"
                    windows[id] = (pid, element)
                    list.append(RemoteWindow(
                        id: id,
                        title: (Self.attribute(element, kAXTitleAttribute) as? String) ?? "",
                        minimized: (Self.attribute(element, kAXMinimizedAttribute) as? Bool) ?? false))
                }
            }
            apps.append(RemoteApp(pid: pid, name: app.localizedName ?? "App", bundleId: app.bundleIdentifier,
                                  icon: icon(for: app), isActive: pid == front, isHidden: app.isHidden, windows: list))
        }
        return apps.sorted { a, b in
            if a.isActive != b.isActive { return a.isActive }
            let ra = rank[a.pid] ?? Int.max, rb = rank[b.pid] ?? Int.max
            if ra != rb { return ra < rb }
            // Then apps with windows (on other Spaces or minimized), then the rest.
            if a.windows.isEmpty != b.windows.isEmpty { return !a.windows.isEmpty }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    func focus(windowId: String?, pid: Int32?) -> (code: String, message: String)? {
        guard AXIsProcessTrusted() else {
            return ("screen_accessibility", "To switch windows, Notchy needs the Accessibility permission on the Mac.")
        }
        if let windowId {
            guard let entry = windows[windowId] else {
                return ("screen_window_gone", "That window has closed. The list is refreshed.")
            }
            let app = NSRunningApplication(processIdentifier: entry.pid)
            if app?.isHidden == true { app?.unhide() }
            if (Self.attribute(entry.element, kAXMinimizedAttribute) as? Bool) == true {
                AXUIElementSetAttributeValue(entry.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
            AXUIElementSetAttributeValue(entry.element, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(entry.element, kAXRaiseAction as CFString)
            bringToFront(entry.pid)
            return nil
        }
        guard let pid, let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else {
            return ("screen_window_gone", "That app has quit. The list is refreshed.")
        }
        if app.isHidden { app.unhide() }
        // Opening it again is what the Dock does: it also brings back a window if none is open.
        if let url = app.bundleURL {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        }
        bringToFront(pid)
        return nil
    }

    func perform(_ action: String) -> (code: String, message: String)? {
        // The Mission Control app: no argument shows all windows, 1 the desktop, 2 the front
        // app's windows, and opening it again undoes it. Works whatever the keyboard
        // shortcuts are set to. It has to be opened through Launch Services, like `open -a`:
        // macOS kills it when it's started directly as a child process (exit 137).
        let arguments: [String]
        switch action {
        case "missionControl": arguments = []
        case "showDesktop": arguments = ["1"]
        case "appWindows": arguments = ["2"]
        default: return ("bad_request", "Unknown action \(action).")
        }
        let url = URL(fileURLWithPath: "/System/Applications/Mission Control.app")
        guard FileManager.default.fileExists(atPath: url.path) else {
            return ("screen_error", "Mission Control isn't at \(url.path) on this Mac.")
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = arguments
        // Arguments only reach a new instance.
        configuration.createsNewApplicationInstance = true
        configuration.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
            if let error {
                Log.warning("Couldn't open Mission Control (\(action)): \(error.localizedDescription)", category: "remote")
            }
        }
        return nil
    }

    private func bringToFront(_ pid: pid_t) {
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        NSRunningApplication(processIdentifier: pid)?.activate()
    }

    /// App pids in the order of their frontmost on-screen window, front first.
    private static func recentOrder() -> [Int32: Int] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [:] }
        var rank: [Int32: Int] = [:]
        for window in info {
            guard (window[kCGWindowLayer as String] as? Int) == 0,
                  let pid = window[kCGWindowOwnerPID as String] as? Int32, rank[pid] == nil else { continue }
            rank[pid] = rank.count
        }
        return rank
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private func icon(for app: NSRunningApplication) -> String? {
        let key = app.bundleURL?.path ?? app.executableURL?.path ?? "\(app.processIdentifier)"
        if let cached = iconCache[key] { return cached }
        guard let image = app.icon,
              let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64, bitsPerSample: 8,
                                            samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        image.draw(in: NSRect(x: 0, y: 0, width: 64, height: 64))
        NSGraphicsContext.restoreGraphicsState()
        let encoded = bitmap.representation(using: .png, properties: [:])?.base64EncodedString()
        iconCache[key] = encoded
        return encoded
    }
}
