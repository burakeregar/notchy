import AppKit
import SwiftUI
class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var panel: TerminalPanel!
    private var notchWindow: NotchWindow?
    private let sessionStore = SessionStore.shared
    private let settings = SettingsManager.shared
    private var hoverHideTimer: Timer?
    private var hoverGlobalMonitor: Any?
    private var hoverLocalMonitor: Any?
    private var hotkeyMonitor: Any?
    /// Whether the panel was opened via notch hover (vs status item click)
    private var panelOpenedViaHover = false
    private let hoverMargin: CGFloat = 15
    private let hoverHideDelay: TimeInterval = 0.06

    func applicationDidFinishLaunching(_ notification: Notification) {
        CrashReporter.install()
        setupStatusItem()
        setupPanel()
        if settings.showNotch {
            setupNotchWindow()
        }
        setupHotkey()
        RemoteAccess.shared.start()
        // Detect in background so launch isn't blocked
        sessionStore.detectAllXcodeProjectsAsync()
        Log.info("Launch complete (notch: \(settings.showNotch), pinned: \(sessionStore.isPinned), sessions restored: \(sessionStore.sessions.count))", category: "lifecycle")
    }

    func applicationWillTerminate(_ notification: Notification) {
        sessionStore.updateClaudeSessions(isQuitting: true)
        KeepAwake.shared.stop()
        RemoteAccess.shared.shutdown()
        CrashReporter.markCleanExit()
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = NSImage(named: "menuIcon") //NSImage(systemSymbolName: "terminal", accessibilityDescription: "Notchy")
            button.image?.isTemplate = true  // lets macOS handle light/dark mode
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
    }

    private func setupPanel() {
        panel = TerminalPanel(sessionStore: sessionStore)
        // When the panel hides for any reason, clean up hover tracking
        NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            guard let self, !self.panel.isVisible else { return }
            self.notchWindow?.endHover()
            self.panelOpenedViaHover = false
            self.stopHoverTracking()
        }
        // When panel becomes key (user clicked on it), stop hover tracking
        // since resign-key will handle hiding from here
        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            if self.panelOpenedViaHover {
                self.panelOpenedViaHover = false
                self.stopHoverTracking()
                // Panel is now in "click mode" — shrink the notch hover state
                // since hover tracking is no longer managing it
                self.notchWindow?.endHover()
            }
        }
    }

    private func setupNotchWindow() {
        notchWindow = NotchWindow { [weak self] in
            self?.notchHovered()
        }
        notchWindow?.isPanelVisible = { [weak self] in
            self?.panel.isVisible ?? false
        }
    }

    private func setupHotkey() {
        // Global monitor: fires when another app is focused (backtick = keyCode 50)
        hotkeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 50,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.function).isEmpty
            else { return }
            DispatchQueue.main.async { self?.togglePanel() }
        }
    }

    private func notchHovered() {
        guard !panel.isVisible else { return }
        showPanelBelowNotch()
        panelOpenedViaHover = true
        startHoverTracking()
        sessionStore.detectAndSwitchAsync()
    }

    private func showPanelBelowNotch() {
        guard let screen = NSScreen.builtIn else { return }
        panel.showPanelCentered(on: screen)
    }

    // MARK: - Hover-to-hide tracking

    private func startHoverTracking() {
        stopHoverTracking()
        hoverGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
            self?.checkHoverBounds()
        }
        hoverLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
            self?.checkHoverBounds()
            return event
        }
    }

    private func stopHoverTracking() {
        hoverHideTimer?.invalidate()
        hoverHideTimer = nil
        if let monitor = hoverGlobalMonitor {
            NSEvent.removeMonitor(monitor)
            hoverGlobalMonitor = nil
        }
        if let monitor = hoverLocalMonitor {
            NSEvent.removeMonitor(monitor)
            hoverLocalMonitor = nil
        }
    }

    private func checkHoverBounds() {
        guard panel.isVisible, panelOpenedViaHover, !sessionStore.isPinned, !sessionStore.isShowingDialog else {
            cancelHoverHide()
            return
        }

        let mouse = NSEvent.mouseLocation
        let inNotch = notchWindow?.frame.insetBy(dx: -hoverMargin, dy: -hoverMargin).contains(mouse) ?? false
        let inPanel = panel.frame.insetBy(dx: -hoverMargin, dy: -hoverMargin).contains(mouse)

        if inNotch || inPanel {
            cancelHoverHide()
        } else {
            scheduleHoverHide()
        }
    }

    private func scheduleHoverHide() {
        guard hoverHideTimer == nil else { return }
        hoverHideTimer = Timer.scheduledTimer(withTimeInterval: hoverHideDelay, repeats: false) { [weak self] _ in
            guard let self else { return }
            // Re-check one more time before hiding (mouse may have returned)
            let mouse = NSEvent.mouseLocation
            let inNotch = self.notchWindow?.frame.insetBy(dx: -self.hoverMargin, dy: -self.hoverMargin).contains(mouse) ?? false
            let inPanel = self.panel.frame.insetBy(dx: -self.hoverMargin, dy: -self.hoverMargin).contains(mouse)
            if !inNotch && !inPanel && !self.sessionStore.isPinned && !self.sessionStore.isShowingDialog {
                self.panel.hidePanel()
                self.notchWindow?.endHover()
                self.panelOpenedViaHover = false
                self.stopHoverTracking()
            }
        }
    }

    private func cancelHoverHide() {
        hoverHideTimer?.invalidate()
        hoverHideTimer = nil
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        showContextMenu()
    }

    private func togglePanel() {
        if panel.isVisible {
            panel.hidePanel()
            notchWindow?.endHover()
            panelOpenedViaHover = false
            stopHoverTracking()
        } else {
            panelOpenedViaHover = false
            // Show panel immediately
            showPanelBelowStatusItem()

            // Then detect projects in background
            sessionStore.detectAndSwitchAsync()
        }
    }

    private func showContextMenu() {
        let menu = NSMenu()

        if !sessionStore.sessions.isEmpty {
            // Most recently used first, so it's easy to pick up where you left off.
            let now = Date()
            for session in sessionStore.sessionsByRecentUse {
                let item = NSMenuItem(
                    title: session.projectName,
                    action: #selector(selectSession(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = session.id
                var details: [String] = []
                if let group = sessionStore.group(withId: session.groupId) {
                    details.append(group.name)
                }
                if let last = session.lastUsedAt {
                    details.append(now.timeIntervalSince(last) < 60
                        ? "Used just now"
                        : "Used " + last.formatted(.relative(presentation: .named, unitsStyle: .wide)))
                }
                if !details.isEmpty {
                    item.subtitle = details.joined(separator: " · ")
                }
                if SessionStore.isRecentlyUsed(session, now: now) {
                    item.image = Self.recentUseDot
                }
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }

        let newItem = NSMenuItem(
            title: "New Session",
            action: #selector(createNewSession),
            keyEquivalent: "n"
        )
        newItem.target = self
        menu.addItem(newItem)

        menu.addItem(.separator())

        menu.addItem(keepAwakeMenuItem())
        menu.addItem(remoteMenuItem())

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(
            title: "Settings\u{2026}",
            action: #selector(openSettings),
            keyEquivalent: ","
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        let logsItem = NSMenuItem(
            title: "Open Logs Folder",
            action: #selector(openLogsFolder),
            keyEquivalent: ""
        )
        logsItem.target = self
        menu.addItem(logsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "Quit Notchy",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        menu.addItem(quitItem)

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    /// "Remote Access": state, who is connected, Remote Ready, pairing and the off switch.
    private func remoteMenuItem() -> NSMenuItem {
        let access = RemoteAccess.shared
        let submenu = NSMenu()
        let state: String
        switch access.phase {
        case .off: state = "Off"
        case .starting: state = "Starting…"
        case .running: state = "On"
        case .needsApproval: state = "Needs approval in Tailscale"
        case .failed: state = "Couldn't turn on"
        }
        let stateItem = NSMenuItem(title: "Remote access: \(state)", action: nil, keyEquivalent: "")
        stateItem.isEnabled = false
        submenu.addItem(stateItem)
        let clients = access.server.readyClients.compactMap { $0.device?.name }
        if !clients.isEmpty {
            let connected = NSMenuItem(title: "Connected: \(clients.joined(separator: ", "))", action: nil, keyEquivalent: "")
            connected.isEnabled = false
            submenu.addItem(connected)
        }
        submenu.addItem(.separator())
        if access.isEnabled {
            let off = NSMenuItem(title: clients.isEmpty ? "Turn Off" : "Turn Off and Disconnect Everyone", action: #selector(turnRemoteOff), keyEquivalent: "")
            off.target = self
            submenu.addItem(off)
            let pair = NSMenuItem(title: "Pair a Device…", action: #selector(openRemoteSettings), keyEquivalent: "")
            pair.target = self
            submenu.addItem(pair)
        } else {
            let on = NSMenuItem(title: "Turn On", action: #selector(turnRemoteOn), keyEquivalent: "")
            on.target = self
            submenu.addItem(on)
        }
        let ready = NSMenuItem(title: "Remote Ready", action: #selector(toggleRemoteReady), keyEquivalent: "")
        ready.target = self
        ready.state = RemoteReady.shared.isOn ? .on : .off
        submenu.addItem(ready)
        submenu.addItem(.separator())
        let settings = NSMenuItem(title: "Remote Settings…", action: #selector(openRemoteSettings), keyEquivalent: "")
        settings.target = self
        submenu.addItem(settings)

        let item = NSMenuItem(title: clients.isEmpty ? "Remote Access" : "Remote Access (\(clients.count) connected)", action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: access.phase == .running ? "iphone.radiowaves.left.and.right" : "iphone.slash", accessibilityDescription: nil)
        item.submenu = submenu
        return item
    }

    @objc private func turnRemoteOn() {
        Task { await RemoteAccess.shared.setEnabled(true) }
    }

    @objc private func turnRemoteOff() {
        RemoteAccess.shared.killSwitch()
    }

    @objc private func toggleRemoteReady() {
        RemoteReady.shared.setOn(!RemoteReady.shared.isOn)
    }

    @objc private func openRemoteSettings() {
        SettingsWindowController.shared.show(tab: .remote) { [weak self] showNotch in
            self?.applyShowNotch(showNotch)
        }
    }

    /// "Keep Mac Awake" with its durations; shows what is running and a way to stop it.
    private func keepAwakeMenuItem() -> NSMenuItem {
        let keepAwake = KeepAwake.shared
        let submenu = NSMenu()

        if let status = keepAwake.statusDescription {
            let remaining = keepAwake.remainingDescription().map { " (\($0) left)" } ?? ""
            let statusItem = NSMenuItem(title: "Awake \(status)\(remaining)", action: nil, keyEquivalent: "")
            statusItem.isEnabled = false
            submenu.addItem(statusItem)
            let stopItem = NSMenuItem(title: "Stop", action: #selector(stopKeepingAwake), keyEquivalent: "")
            stopItem.target = self
            submenu.addItem(stopItem)
            submenu.addItem(.separator())
        }

        let choices: [(title: String, hours: Int)] = [("Until Stopped", 0), ("For 1 Hour", 1), ("For 3 Hours", 3), ("For 5 Hours", 5)]
        for choice in choices {
            let item = NSMenuItem(title: choice.title, action: #selector(keepAwake(_:)), keyEquivalent: "")
            item.target = self
            item.tag = choice.hours
            let duration: KeepAwake.Duration = choice.hours == 0 ? .untilStopped : .hours(choice.hours)
            item.state = keepAwake.duration == duration ? .on : .off
            submenu.addItem(item)
        }

        let item = NSMenuItem(title: "Keep Mac Awake", action: nil, keyEquivalent: "")
        item.submenu = submenu
        item.state = keepAwake.isActive ? .on : .off
        if let status = keepAwake.statusDescription {
            item.subtitle = "On \(status)" + (keepAwake.remainingDescription().map { ", \($0) left" } ?? "")
        }
        return item
    }

    /// Choosing a duration (again) starts a fresh run of that length.
    @objc private func keepAwake(_ sender: NSMenuItem) {
        KeepAwake.shared.start(sender.tag == 0 ? .untilStopped : .hours(sender.tag))
    }

    @objc private func stopKeepingAwake() {
        KeepAwake.shared.stop()
    }

    /// Green dot marking sessions used in the last 24 hours, matching the tab tint.
    private static let recentUseDot: NSImage = {
        let image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: "Used in the last 24 hours")!
            .withSymbolConfiguration(.init(pointSize: 7, weight: .regular).applying(.init(paletteColors: [.systemGreen])))!
        return image
    }()

    @objc private func selectSession(_ sender: NSMenuItem) {
        guard let sessionId = sender.representedObject as? UUID else { return }
        sessionStore.selectSession(sessionId)
        showPanelBelowStatusItem()
    }

    @objc private func createCheckpoint(_ sender: NSMenuItem) {
        guard let sessionId = sender.representedObject as? UUID else { return }
        sessionStore.createCheckpoint(for: sessionId)
    }

    @objc private func restoreLastCheckpoint(_ sender: NSMenuItem) {
        guard let sessionId = sender.representedObject as? UUID,
              let session = sessionStore.sessions.first(where: { $0.id == sessionId }),
              let dir = session.projectPath else { return }
        let projectDir = (dir as NSString).deletingLastPathComponent
        CheckpointManager.shared.checkpoints(for: session.projectName, in: projectDir) { [weak self] checkpoints in
            guard let latest = checkpoints.first else { return }
            self?.sessionStore.restoreCheckpoint(latest, for: sessionId)
        }
    }

    @objc private func openSettings() {
        SettingsWindowController.shared.show { [weak self] showNotch in
            self?.applyShowNotch(showNotch)
        }
    }

    private func applyShowNotch(_ showNotch: Bool) {
        if showNotch {
            if notchWindow == nil { setupNotchWindow() }
        } else {
            notchWindow?.orderOut(nil)
            notchWindow = nil
        }
    }

    @objc private func openLogsFolder() {
        CrashReporter.openLogsFolder()
    }

    @objc private func createNewSession() {
        sessionStore.createQuickSession()
        showPanelBelowStatusItem()
    }

    private func showPanelBelowStatusItem() {
        if let button = statusItem.button,
           let window = button.window {
            let buttonRect = button.convert(button.bounds, to: nil)
            let screenRect = window.convertToScreen(buttonRect)
            panel.showPanel(below: screenRect)
        }
    }

}
