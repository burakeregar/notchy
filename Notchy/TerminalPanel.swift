import AppKit
import SwiftUI

class ClickThroughHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

class TerminalPanel: NSPanel {
    private let sessionStore: SessionStore
    private static let collapsedHeight: CGFloat = 44
    private var expandedHeight: CGFloat = 500

    /// The "full size" preset: nearly the full screen width, and tall enough to
    /// reach this share of the screen height from the top.
    private static let presetSideMargin: CGFloat = 12
    private static let presetHeightFraction: CGFloat = 0.825
    /// Frame to go back to when the full size button is pressed again.
    private var frameBeforePreset: NSRect?

    init(sessionStore: SessionStore) {
        self.sessionStore = sessionStore

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 400),
            styleMask: [.borderless, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )

        isFloatingPanel = true
        level = .floating
        isMovableByWindowBackground = false
        backgroundColor = .clear
        hasShadow = true
        isOpaque = false
        animationBehavior = .none
        hidesOnDeactivate = false
        minSize = NSSize(width: 480, height: 300)

        let contentView = PanelContentView(
            sessionStore: sessionStore,
            onClose: { [weak self] in self?.hidePanel() },
            onToggleExpand: { [weak self] in self?.handleToggleExpand() },
            onFullSize: { [weak self] in self?.toggleFullSize() }
        )
        let hosting = ClickThroughHostingView(rootView: contentView)
        self.contentView = hosting

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidResignKey),
            name: NSWindow.didResignKeyNotification,
            object: self
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidBecomeKey),
            name: NSWindow.didBecomeKeyNotification,
            object: self
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleHidePanel),
            name: .NotchyHidePanel,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleExpandPanel),
            name: .NotchyExpandPanel,
            object: nil
        )
    }

    func showPanel(below rect: NSRect) {
        if let screen = NSScreen.main {
            let panelWidth = frame.width
            let panelHeight = frame.height
            // Keep a wide panel on screen instead of centering it past the edge.
            let visible = screen.visibleFrame
            let x = max(visible.minX, min(rect.midX - panelWidth / 2, visible.maxX - panelWidth))
            let y = visible.maxY - panelHeight
            setFrameOrigin(NSPoint(x: x, y: y))
        }
        makeKeyAndOrderFront(nil)
        NotificationCenter.default.post(name: .NotchyNotchStatusChanged, object: nil)
    }

    func showPanelCentered(on screen: NSScreen) {
        let screenFrame = screen.frame
        let panelWidth = frame.width
        let panelHeight = frame.height
        let x = screenFrame.midX - panelWidth / 2
        let y = screenFrame.maxY - panelHeight
        setFrameOrigin(NSPoint(x: x, y: y))
        makeKeyAndOrderFront(nil)
        NotificationCenter.default.post(name: .NotchyNotchStatusChanged, object: nil)
    }

    func hidePanel() {
        orderOut(nil)
    }

    /// Resize to the preset size, keeping the top edge where it is. Pressing it
    /// again while still at that size goes back to the previous frame. Nothing is
    /// locked: the panel stays freely resizable.
    private func toggleFullSize() {
        guard let screen = screen ?? NSScreen.main else { return }

        if !sessionStore.isTerminalExpanded {
            sessionStore.isTerminalExpanded = true
            minSize = NSSize(width: 480, height: 300)
            updateOpacity()
        }
        var current = frame
        if current.height < minSize.height {
            // Was collapsed to the tab bar: remember the expanded height instead.
            current.origin.y -= expandedHeight - current.height
            current.size.height = expandedHeight
        }

        let screenFrame = screen.frame
        let width = screenFrame.width - 2 * Self.presetSideMargin
        let top = frame.maxY
        let bottom = max(screen.visibleFrame.minY, screenFrame.maxY - (screenFrame.height * Self.presetHeightFraction).rounded())
        let preset = NSRect(x: screenFrame.midX - width / 2, y: bottom, width: width, height: top - bottom)

        if let previous = frameBeforePreset, Self.isClose(frame, preset) {
            frameBeforePreset = nil
            setFrame(previous, display: true, animate: false)
        } else {
            frameBeforePreset = current
            setFrame(preset, display: true, animate: false)
        }
    }

    private static func isClose(_ a: NSRect, _ b: NSRect) -> Bool {
        abs(a.minX - b.minX) < 2 && abs(a.minY - b.minY) < 2 && abs(a.width - b.width) < 2 && abs(a.height - b.height) < 2
    }

    private func handleToggleExpand() {
        updateOpacity()
        if sessionStore.isTerminalExpanded {
            // Expanding: restore saved height, anchor top edge
            let newHeight = expandedHeight
            var newFrame = frame
            newFrame.origin.y -= (newHeight - frame.height)
            newFrame.size.height = newHeight
            minSize = NSSize(width: 480, height: 300)
            setFrame(newFrame, display: true, animate: false)
        } else {
            // Collapsing: save current height, shrink to tab bar only
            expandedHeight = frame.height
            let newHeight = Self.collapsedHeight
            var newFrame = frame
            newFrame.origin.y += (frame.height - newHeight)
            newFrame.size.height = newHeight
            minSize = NSSize(width: 480, height: Self.collapsedHeight)
            setFrame(newFrame, display: true, animate: false)
        }
    }

    @objc private func handleHidePanel() {
        hidePanel()
    }

    @objc private func handleExpandPanel() {
        handleToggleExpand()
    }

    @objc private func windowDidBecomeKey(_ notification: Notification) {
        sessionStore.panelDidBecomeKey()
        updateOpacity()
    }

    @objc private func windowDidResignKey(_ notification: Notification) {
        if !sessionStore.isPinned && !sessionStore.isShowingDialog && attachedSheet == nil && childWindows?.isEmpty ?? true {
            hidePanel()
        }
        updateOpacity()
    }

    private func updateOpacity() {
        let collapsed = !sessionStore.isTerminalExpanded
        let unfocused = !isKeyWindow
        // Collapsed + unfocused: dim the whole window
        alphaValue = (collapsed && unfocused) ? 0.8 : 1.0
        // Expanded + unfocused: clear window background so SwiftUI chrome
        // transparency shows through (terminal stays opaque via its own view)
        backgroundColor = .clear
    }

    override func sendEvent(_ event: NSEvent) {
        let wasKey = isKeyWindow
        super.sendEvent(event)
        // When the panel wasn't key, the first click just activates the window.
        // Re-send it so SwiftUI controls (tabs, buttons) process the click too.
        // Not when the first pass ran a tracking loop (a resize or drag on the
        // window edge reads events up to the mouse-up): replaying a mouse-down
        // whose button is already released starts a loop that waits forever.
        let ranTrackingLoop = NSApp.currentEvent.map { $0.type != event.type || $0.timestamp != event.timestamp } ?? true
        if !wasKey && event.type == .leftMouseDown && !ranTrackingLoop {
            super.sendEvent(event)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers == "s" {
            sessionStore.createCheckpointForActiveSession()
            return true
        }
        if event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers == "t" {
            sessionStore.createQuickSession()
            return true
        }
        if handleFindShortcut(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Cmd+F opens the active terminal's find bar, Cmd+G and Cmd+Shift+G step through matches.
    private func handleFindShortcut(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased()
        guard modifiers.contains(.command), modifiers.isDisjoint(with: [.option, .control]),
              key == "f" || key == "g",
              let id = sessionStore.activeSessionId,
              let terminal = TerminalManager.shared.existingTerminal(for: id) else { return false }
        switch (key, modifiers.contains(.shift)) {
        case ("f", false): terminal.showFindBar()
        case ("g", false): terminal.findNextMatch()
        case ("g", true): terminal.findPreviousMatch()
        default: return false
        }
        return true
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
