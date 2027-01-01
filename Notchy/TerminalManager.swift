import AppKit
import SwiftTerm

class ClickThroughTerminalView: LocalProcessTerminalView {
    var sessionId: UUID?
    private var keyMonitor: Any?
    private var statusDebounceWork: DispatchWorkItem?
    /// Held here because the view only keeps a weak reference to its delegate.
    private var linkDelegate: TerminalLinkDelegate?
    private var mouseDownMonitor: Any?
    /// Where the current click began, and whether the panel already had the focus.
    private var lastMouseDown: (location: NSPoint, windowWasKey: Bool)?
    /// A plain click on a link, waiting to see that it isn't the first half of a double-click.
    private var pendingLinkOpen: DispatchWorkItem?
    /// Long enough for the second click of a double-click to arrive, short enough not to feel slow.
    private static let linkOpenDelay: TimeInterval = 0.25
    private lazy var promptEditor = PromptEditor(view: self)
    /// The colored name last looked up under the pointer, so moving along it doesn't search again.
    private var lookedUpName: (row: Int, columns: Range<Int>)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
        installArrowKeyMonitor()
        installJumpToBottomButton()
        installLinkDelegate()
        installRemoteBanner()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerForDraggedTypes([.fileURL])
        installArrowKeyMonitor()
        installJumpToBottomButton()
        installLinkDelegate()
        installRemoteBanner()
    }

    /// Routes clicks on links and file paths through `LinkOpener`.
    private func installLinkDelegate() {
        let delegate = TerminalLinkDelegate(view: self)
        linkDelegate = delegate
        terminalDelegate = delegate
        // SwiftTerm's default (.hoverWithModifier) only lets links be clicked while
        // Command is held. With .hover a plain click reaches linkClicked(_:) too, and
        // the link under the pointer is underlined.
        linkHighlightMode = .hover
        // SwiftTerm reports a link on every mouse-up over one, including the end of a
        // drag selection and both halves of a double-click. Remembering the mouse-down
        // lets linkClicked(_:) tell a deliberate click from those.
        mouseDownMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .mouseMoved]) { [weak self] event in
            guard let self, let window = self.window, event.window === window else { return event }
            if event.type == .mouseMoved {
                self.linkFileName(under: event)
                return event
            }
            if event.type == .leftMouseUp {
                self.handleMouseUp(event)
                return event
            }
            self.pendingLinkOpen?.cancel()
            self.pendingLinkOpen = nil
            // Monitors run before the window handles the click, so this is still the
            // state from before it.
            self.lastMouseDown = (event.locationInWindow, window.isKeyWindow)
            self.lookedUpName = nil
            self.linkFileName(under: event)
            return event
        }
    }

    /// Turns a colored file or folder name under the pointer into a link, before the view
    /// handles the event and looks for one.
    private func linkFileName(under event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let cell = caretFrame.size
        guard bounds.contains(point), cell.width > 0, cell.height > 0 else { return }
        let terminal = getTerminal()
        let column = Int(point.x / cell.width)
        let row = Int((frame.height - point.y) / cell.height) + terminal.buffer.yDisp + linesTop()
        if let last = lookedUpName, last.row == row, last.columns.contains(column) { return }
        lookedUpName = FileNameLinks.link(row: row, column: column, in: terminal, directory: workingDirectory)
            .map { (row, $0) }
    }

    private var workingDirectory: String? {
        sessionId.flatMap { id in SessionStore.shared.sessions.first { $0.id == id }?.workingDirectory }
    }

    /// Clicks in the prompt place the cursor there (once) or select all of it (three times).
    /// Double-clicking a word and dragging are selected by SwiftTerm itself.
    private func handleMouseUp(_ event: NSEvent) {
        guard let down = lastMouseDown, down.windowWasKey,
              hypot(event.locationInWindow.x - down.location.x, event.locationInWindow.y - down.location.y) < 4,
              // Option-click places the cursor too, even on a link (see linkClicked).
              event.modifierFlags.intersection([.command, .shift, .control]).isEmpty,
              bounds.contains(convert(event.locationInWindow, from: nil)),
              // Not on a control over the text (find bar, Jump to bottom).
              superview.map({ hitTest($0.convert(event.locationInWindow, from: nil)) === self }) ?? true,
              window?.firstResponder === self else { return }
        // After the view has handled the event itself, so it's known whether this was a link.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pendingLinkOpen == nil else { return }
            switch event.clickCount {
            case 1: self.promptEditor.click(event)
            case 3: self.promptEditor.tripleClick(event)
            default: break
            }
        }
    }

    /// Called for every mouse-up over a link or file path.
    ///
    /// Command-click acts at once (show in Finder, or pick a browser). A plain click
    /// opens the link only when it is clearly meant as one: a single click, without
    /// dragging, in a panel that already had the focus. It waits a moment first, so
    /// double-clicking a word inside a path selects the word instead of opening it.
    /// This holds in the prompt being edited too (a pasted screenshot path is worth
    /// checking before sending it); Option-click places the cursor inside a link there.
    func linkClicked(_ link: String) {
        let directory = workingDirectory
        let event = NSApp.currentEvent
        let flags = event?.modifierFlags ?? NSEvent.modifierFlags
        if flags.contains(.command) {
            LinkOpener.open(link, relativeTo: directory, commandClick: true, in: self)
            return
        }
        guard !flags.contains(.option) else { return }

        guard let event, event.type == .leftMouseUp, event.clickCount == 1,
              let down = lastMouseDown, down.windowWasKey else { return }
        let moved = hypot(event.locationInWindow.x - down.location.x, event.locationInWindow.y - down.location.y)
        guard moved < 4 else { return }

        pendingLinkOpen?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.pendingLinkOpen = nil
            LinkOpener.open(link, relativeTo: directory)
        }
        pendingLinkOpen = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.linkOpenDelay, execute: work)
    }

    // MARK: - Keep the reading position while output streams

    /// False while the user has scrolled up to read. SwiftTerm moves the view to
    /// the bottom on every new line of output (its own "user is scrolling" flag is
    /// never set on macOS and isn't public), so while this is false the view is
    /// put back on the same text after each chunk of output.
    private var followsOutput = true
    var isFollowingOutput: Bool { followsOutput }
    private var isFeeding = false
    /// Index of the first line still held in the scrollback, i.e. how many lines
    /// have been dropped off the top so far. Mirrors SwiftTerm's internal
    /// `linesTop`, found by probing `getScrollInvariantLine`.
    private var knownLinesTop = 0
    private let jumpToBottomButton = NSButton()

    func linesTop() -> Int {
        let terminal = getTerminal()
        if terminal.getScrollInvariantLine(row: knownLinesTop) == nil {
            if terminal.getScrollInvariantLine(row: 0) != nil {
                knownLinesTop = 0 // buffer was cleared or reset
            } else {
                // Lines were dropped off the top; there is always at least a screenful left.
                var row = knownLinesTop + 1
                while terminal.getScrollInvariantLine(row: row) == nil, row < knownLinesTop + 1_000_000 { row += 1 }
                knownLinesTop = row
            }
        } else if knownLinesTop > 0, terminal.getScrollInvariantLine(row: knownLinesTop - 1) != nil {
            // Reset and grown again since the last probe: rescan from the start.
            var row = 0
            while terminal.getScrollInvariantLine(row: row) == nil { row += 1 }
            knownLinesTop = row
        }
        return knownLinesTop
    }

    /// The top visible line, counted from the start of everything ever printed,
    /// so it stays valid when old lines are dropped from the scrollback.
    private func readingAnchor() -> Int? {
        followsOutput ? nil : getTerminal().buffer.yDisp + linesTop()
    }

    private func restoreReadingPosition(_ anchor: Int) {
        let terminal = getTerminal()
        let top = linesTop()
        // The text we were reading is gone (e.g. Claude Code cleared and
        // redrew the screen): go back to following the output.
        guard terminal.getScrollInvariantLine(row: max(anchor, top) + terminal.rows - 1) != nil else {
            followsOutput = true
            updateJumpToBottomButton()
            return
        }
        let row = max(anchor - top, 0)
        if row != terminal.buffer.yDisp {
            scrollTo(row: row)
        }
    }

    /// Called for every scroll: user scrolls (wheel, scroller) and output.
    /// Only user scrolls decide whether to follow the output.
    override func scrolled(source: TerminalView, position: Double) {
        super.scrolled(source: source, position: position)
        guard !isFeeding else { return }
        followsOutput = !canScroll || position >= 1
        updateJumpToBottomButton()
    }

    private func installJumpToBottomButton() {
        let button = jumpToBottomButton
        button.title = "Jump to bottom"
        button.image = NSImage(systemSymbolName: "arrow.down", accessibilityDescription: nil)
        button.imagePosition = .imageLeading
        button.bezelStyle = .glass
        button.controlSize = .small
        button.font = .systemFont(ofSize: 11, weight: .medium)
        button.appearance = NSAppearance(named: .darkAqua)
        button.target = self
        button.action = #selector(jumpToBottom)
        button.isHidden = true
        button.sizeToFit()
        addSubview(button)
    }

    private func updateJumpToBottomButton() {
        jumpToBottomButton.isHidden = followsOutput
        positionJumpToBottomButton()
    }

    private func positionJumpToBottomButton() {
        let size = jumpToBottomButton.frame.size
        let scrollerWidth = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .overlay)
        let x = bounds.maxX - size.width - scrollerWidth - 12
        let y = isFlipped ? bounds.maxY - size.height - 10 : bounds.minY + 10
        jumpToBottomButton.setFrameOrigin(NSPoint(x: x, y: y))
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        positionJumpToBottomButton()
        positionRemoteBanner()
        // SwiftTerm fits the grid to the frame; while a phone controls the size, put its grid back.
        if let grid = remoteGrid, grid.cols != getTerminal().cols || grid.rows != getTerminal().rows {
            applyRemoteGrid()
        }
    }

    // MARK: - Remote control (see Remote/NotchyRemoteHost.swift)

    /// The grid a remote client has set, or nil when the view's frame decides the size.
    var remoteGrid: (cols: Int, rows: Int)? {
        didSet { applyRemoteGrid() }
    }
    /// Name of the device controlling the size, for the banner.
    var remoteControllerName: String? {
        didSet { updateRemoteBanner() }
    }
    private let remoteBanner = NSButton()

    private func applyRemoteGrid() {
        if let grid = remoteGrid {
            let terminal = getTerminal()
            guard grid.cols != terminal.cols || grid.rows != terminal.rows else { return }
            terminal.resize(cols: grid.cols, rows: grid.rows)
            // Tells the PTY (SIGWINCH) and TerminalManager, like a frame change does.
            sizeChanged(source: terminal)
            needsDisplay = true
        } else {
            // Let SwiftTerm fit the grid to the frame again.
            super.setFrameSize(frame.size)
            needsDisplay = true
        }
    }

    private func installRemoteBanner() {
        let button = remoteBanner
        button.bezelStyle = .glass
        button.controlSize = .small
        button.font = .systemFont(ofSize: 11, weight: .medium)
        button.image = NSImage(systemSymbolName: "iphone", accessibilityDescription: nil)
        button.imagePosition = .imageLeading
        button.appearance = NSAppearance(named: .darkAqua)
        button.target = self
        button.action = #selector(takeBackFromRemote)
        button.isHidden = true
        addSubview(button)
    }

    private func updateRemoteBanner() {
        if let name = remoteControllerName {
            remoteBanner.title = "Controlled from \(name) · click to take back"
            remoteBanner.sizeToFit()
            remoteBanner.isHidden = false
        } else {
            remoteBanner.isHidden = true
        }
        positionRemoteBanner()
    }

    private func positionRemoteBanner() {
        let size = remoteBanner.frame.size
        let x = bounds.maxX - size.width - NSScroller.scrollerWidth(for: .regular, scrollerStyle: .overlay) - 12
        let y = isFlipped ? bounds.minY + 8 : bounds.maxY - size.height - 8
        remoteBanner.setFrameOrigin(NSPoint(x: x, y: y))
    }

    @objc private func takeBackFromRemote() {
        guard let id = sessionId else { return }
        RemoteAccess.shared.localInput(in: id)
    }

    // MARK: - Find (Cmd+F)

    /// SwiftTerm has its own find bar (case, regex and whole-word options, Return and
    /// Shift+Return step through matches, Esc closes it), opened from the Find menu
    /// commands. Notchy has no menu, so `TerminalPanel` calls these for the shortcuts.
    func showFindBar() { performTextFinder(.showFindInterface) }
    func findNextMatch() { performTextFinder(.nextMatch) }
    func findPreviousMatch() { performTextFinder(.previousMatch) }

    private func performTextFinder(_ action: NSTextFinder.Action) {
        let item = NSMenuItem()
        item.tag = action.rawValue
        performTextFinderAction(item)
    }

    /// The find bar follows the system appearance; the terminal is always dark.
    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        if subview is NSVisualEffectView {
            subview.appearance = NSAppearance(named: .darkAqua)
        }
    }

    @objc private func jumpToBottom() {
        scroll(toPosition: 1)
        followsOutput = true
        updateJumpToBottomButton()
        window?.makeFirstResponder(self)
    }

    deinit {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = mouseDownMonitor {
            NSEvent.removeMonitor(monitor)
        }
        pendingLinkOpen?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    /// Repaint the whole terminal whenever its window comes back (becomes key or
    /// visible again), in case AppKit discarded the layer's contents while hidden.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        guard let window else { return }
        center.addObserver(self, selector: #selector(windowNeedsRepaint), name: NSWindow.didBecomeKeyNotification, object: window)
        center.addObserver(self, selector: #selector(windowNeedsRepaint), name: NSWindow.didChangeOcclusionStateNotification, object: window)
        needsDisplay = true
    }

    /// Cmd+C. When a multi-line selection looks hard-wrapped by the TUI, copy a
    /// version with those breaks removed and open an editor to review it.
    /// Otherwise copy exactly what SwiftTerm would.
    override func copy(_ sender: Any) {
        guard let original = getSelection(), original.contains("\n") else {
            super.copy(sender)
            return
        }
        let cleaned = SmartCopy.unwrap(original, columns: getTerminal().cols)
        guard cleaned != original else {
            super.copy(sender)
            return
        }
        SmartCopyController.shared.present(original: original, cleaned: cleaned, from: self)
    }

    /// SwiftTerm clears the selection on every chunk of output (and every
    /// linefeed) while `allowMouseReporting` is true, which is its default. With
    /// Claude Code redrawing its spinner several times a second that makes
    /// selecting text impossible while a session is working. Only enable mouse
    /// reporting while the running program has actually asked for mouse events
    /// (vim, htop, ...); otherwise keep it off so selections survive output.
    /// Runs after each feed, so a mode switch takes effect on the next chunk.
    private func syncMouseReporting() {
        let wantsMouse = getTerminal().mouseMode != .off
        if allowMouseReporting != wantsMouse {
            allowMouseReporting = wantsMouse
            Log.info("Mouse reporting \(wantsMouse ? "on" : "off") for session \(sessionId?.uuidString ?? "?")", category: "terminal")
        }
    }

    @objc private func windowNeedsRepaint(_ notification: Notification) {
        guard window?.occlusionState.contains(.visible) ?? false else { return }
        needsDisplay = true
    }

    /// Intercept arrow key events locally and send standard VT100/xterm sequences
    /// to avoid kitty keyboard protocol (CSI u) encoding issues.
    private func installArrowKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self, self.window?.firstResponder === self else { return event }
            return self.handleKeyDown(event)
        }
    }

    /// Returns the event if the terminal should handle it as usual, nil if it's dealt with.
    private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        if promptEditor.isBusy {
            promptEditor.hold(event)
            return nil
        }

        // Typing counts as using the tab; Cmd shortcuts (copy, new tab, ...) don't.
        // Paste is recorded in paste(_:).
        if !event.modifierFlags.contains(.command) {
            recordUse()
            // Typing means you're back at the prompt; Page Up/Down, Home and End don't.
            if !followsOutput, ![116, 121, 115, 119].contains(event.keyCode) {
                jumpToBottom()
            }
        }

        if handleUndo(event) || handlePromptEditing(event) { return nil }

        let arrowCode: String?
        switch event.keyCode {
        case 126: arrowCode = "A" // Up
        case 125: arrowCode = "B" // Down
        case 124: arrowCode = "C" // Right
        case 123: arrowCode = "D" // Left
        default: arrowCode = nil
        }

        guard let code = arrowCode else { return event }

        let mods = event.modifierFlags.intersection([.shift, .option, .control])
        if mods.isEmpty {
            send(txt: "\u{1b}[\(code)")
        } else {
            var modifier = 1
            if mods.contains(.shift) { modifier += 1 }
            if mods.contains(.option) { modifier += 2 }
            if mods.contains(.control) { modifier += 4 }
            send(txt: "\u{1b}[1;\(modifier)\(code)")
        }
        return nil // consume the event
    }

    /// A key that was typed while the prompt was being edited, now that it's its turn.
    func replay(_ event: NSEvent) {
        guard let event = handleKeyDown(event) else { return }
        if event.modifierFlags.contains(.command),
           window?.performKeyEquivalent(with: event) == true || NSApp.mainMenu?.performKeyEquivalent(with: event) == true {
            return
        }
        keyDown(with: event)
    }

    /// The keys that make the prompt work like a text field (see `PromptEditor`).
    private func handlePromptEditing(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased()

        if modifiers == .command {
            switch (key, event.keyCode) {
            case ("a", _):
                return promptEditor.selectAll()
            case ("x", _) where promptEditor.hasSelection:
                copy(self)
                promptEditor.deleteSelection()
            case (_, 51) where promptEditor.hasSelection:
                promptEditor.deleteSelection()
            case (_, 51):
                send(txt: "\u{15}") // Ctrl+U, delete to the start of the line
            case (_, 123):
                send(txt: "\u{01}") // Ctrl+A, start of line
            case (_, 124):
                send(txt: "\u{05}") // Ctrl+E, end of line
            default:
                return false
            }
            recordUse()
            return true
        }

        guard selectionActive, modifiers.isDisjoint(with: [.command, .control]), promptEditor.hasSelection else { return false }
        switch event.keyCode {
        case 51, 117: // Backspace, forward delete
            promptEditor.deleteSelection()
            return true
        case 123 where modifiers.isEmpty, 124 where modifiers.isEmpty: // Left, right
            promptEditor.collapseSelection(toStart: event.keyCode == 123)
            return true
        default:
            // Typing replaces the selection. Function keys, Return, Tab and Esc don't count;
            // a dead key (´, ¨) has no characters yet but does.
            let scalar = event.characters?.unicodeScalars.first
            guard scalar.map({ $0.value >= 32 && !(0xF700...0xF8FF).contains($0.value) }) ?? true else { return false }
            promptEditor.deleteSelection { [weak self] in self?.keyDown(with: event) }
            return true
        }
    }

    /// Cmd+Z. The text being edited belongs to the program in the terminal, so undo is
    /// that program's job: send Ctrl+_, which is undo in Claude Code, zsh, bash and other
    /// readline prompts. They treat a paste as one edit, so one press takes all of it back.
    private func handleUndo(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
              event.charactersIgnoringModifiers?.lowercased() == "z" else { return false }
        recordUse()
        if !followsOutput { jumpToBottom() }
        send(txt: "\u{1f}")
        return true
    }

    private func recordUse() {
        guard let id = sessionId else { return }
        SessionStore.shared.recordUse(of: id)
        // Someone is typing at the Mac: it takes the size back from a phone.
        RemoteAccess.shared.localInput(in: id)
    }

    override func paste(_ sender: Any) {
        recordUse()
        // Replaces the selected part of the prompt, if there is one.
        promptEditor.deleteSelection { super.paste(sender) }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        return .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let items = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] else {
            return false
        }
        let paths = items.map { "'" + $0.path.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
        send(txt: paths)
        recordUse()
        return true
    }

    /// Returns all visible lines from the terminal buffer.
    ///
    /// Must run on the main thread: SwiftTerm mutates the buffer on the main
    /// thread (feed/resize), and the `CircularList` of lines is not thread-safe.
    /// Reading it concurrently caused every crash seen so far (use-after-free in
    /// `CircularBufferLineList.subscript.read`).
    private func extractAllLines() -> [String]? {
        dispatchPrecondition(condition: .onQueue(.main))
        let terminal = getTerminal()
        // A phone in control can make the grid short; the status must keep working then.
        guard terminal.rows >= 20 || (remoteGrid != nil && terminal.rows >= 8) else { return nil }
        var lineTexts: [String] = []
        lineTexts.reserveCapacity(terminal.rows)
        for row in 0..<terminal.rows {
            guard let line = terminal.getLine(row: row) else {
                lineTexts.append(String(repeating: " ", count: terminal.cols))
                continue
            }
            // One call per row instead of one `getCharacter` per cell.
            let text = line.translateToString(trimRight: false, startCol: 0, endCol: terminal.cols) { cell in
                let ch = cell.getCharacter()
                return ch == "\u{0}" ? " " : ch
            }
            lineTexts.append(text)
        }
        return lineTexts
    }

    /// Returns the last 20 non-blank lines from the given lines, joined by newlines.
    private func relevantText(from lines: [String]) -> String {
        let nonBlankLines = lines.filter { !$0.allSatisfy({ $0 == " " }) }
        return nonBlankLines.suffix(20).joined(separator: "\n")
    }

    /// Returns the last 20 non-blank lines of terminal output above the prompt separator.
    func extractVisibleText() -> String? {
        guard let lineTexts = extractAllLines() else { return nil }
        return Self.textAboveSeparator(lineTexts)
    }

    /// Returns the last 20 non-blank lines of the full terminal output (including prompt area).
    func extractFullVisibleText() -> String? {
        guard let lineTexts = extractAllLines() else { return nil }
        return relevantText(from: lineTexts)
    }

    override func dataReceived(slice: ArraySlice<UInt8>) {
        let anchor = readingAnchor()
        isFeeding = true
        super.dataReceived(slice: slice)
        isFeeding = false
        if let anchor { restoreReadingPosition(anchor) }
        syncMouseReporting()

        guard let id = sessionId else { return }
        RemoteAccess.shared.terminalOutput(in: id, bytes: slice)

        // Debounce status checks so a burst of output triggers one evaluation.
        // The evaluation stays on the main thread: the buffer read is now a
        // handful of per-row calls, and the classification is a few string
        // scans over at most ~50 short lines, so it is cheap enough here.
        statusDebounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.evaluateStatus(for: id)
        }
        statusDebounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func evaluateStatus(for id: UUID) {
        guard let lines = extractAllLines() else { return }
        let visibleText = Self.textAboveSeparator(lines)
        let fullText = relevantText(from: lines)

        let newStatus: TerminalStatus

        if Self.hasTokenCounterLine(visibleText) || fullText.contains("esc to interrupt") {
            newStatus = .working
        }
        else if fullText.contains("Esc to cancel") || Self.hasUserPrompt(fullText) {
            newStatus = .waitingForInput
        } else if visibleText.contains("Interrupted") {
            newStatus = .interrupted
        } else {
            newStatus = .idle
        }

        if !SessionStore.shared.sessions.contains(where: {$0.id == id && $0.terminalStatus == newStatus}) {
            SessionStore.shared.updateTerminalStatus(id, status: newStatus)
        }
    }

    /// Last 20 non-blank lines above the last horizontal rule (Claude's prompt separator).
    private static func textAboveSeparator(_ lines: [String]) -> String {
        var lineTexts = lines
        let separator = "────────"
        if let lastSeparatorIndex = lineTexts.lastIndex(where: { $0.contains(separator) }) {
            lineTexts = Array(lineTexts.prefix(lastSeparatorIndex))
        }
        let nonBlankLines = lineTexts.filter { !$0.allSatisfy({ $0 == " " }) }
        return nonBlankLines.suffix(20).joined(separator: "\n")
    }

    /// Checks whether the text contains a Claude spinner character (visible during working state)
    private static let spinnerCharacters: Set<Character> = ["·", "✢", "✳", "✶", "✻", "✽"]

    /// Checks for a line like "Idle for 30s" — must contain " for " and end with "s",
    /// but must NOT contain parentheses (which indicate thinking duration, not true idle).
    private static func hasIdleForLine(_ text: String) -> Bool {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.contains { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.contains(" for ") else { return false }
            guard trimmed.hasSuffix("s") else { return false }
            guard !trimmed.contains("(") && !trimmed.contains(")") else { return false }
            return true
        }
    }

    /// Checks for the user prompt indicator: ❯ followed by a digit (1-9)
    private static func hasUserPrompt(_ text: String) -> Bool {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.contains { line in
            let trimmed = line.drop(while: { $0 == " " })
            return trimmed.hasPrefix("❯") &&
                trimmed.dropFirst().first == " " &&
                trimmed.dropFirst(2).first?.isNumber == true
        }
    }

    private static func hasTokenCounterLine(_ text: String) -> Bool {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.contains { line in
            guard let first = line.first, spinnerCharacters.contains(first) else { return false }
            guard line.dropFirst().first == " " else { return false }
            return line.contains("…")
        }
    }
}

class TerminalManager: NSObject, LocalProcessTerminalViewDelegate {
    static let shared = TerminalManager()

    private var terminals: [UUID: LocalProcessTerminalView] = [:]

    /// Terminals that were started with a claude command that hasn't been seen running yet,
    /// with the time they started.
    private var awaitingClaude: [UUID: Date] = [:]
    /// How long to wait for that claude before concluding it isn't running. Generous: a slow
    /// shell profile, or a folder trust or login question, can come first.
    private static let claudeStartGrace: TimeInterval = 60

    enum ClaudeState {
        case running(ClaudeSessionRecord)
        case notRunning
        /// No terminal yet, or its claude is still starting.
        case unknown
    }

    /// Which Claude Code conversation is open in a tab's terminal.
    func claudeState(for sessionId: UUID, configDir: String?) -> ClaudeState {
        guard let process = terminals[sessionId]?.process else { return .unknown }
        if process.running, let record = ClaudeSessionTracker.current(ptyDescriptor: process.childfd, configDir: configDir) {
            awaitingClaude[sessionId] = nil
            return .running(record)
        }
        if let started = awaitingClaude[sessionId], Date().timeIntervalSince(started) < Self.claudeStartGrace {
            return .unknown
        }
        return .notRunning
    }

    /// Whether a shell is currently running for this session.
    func hasTerminal(for sessionId: UUID) -> Bool {
        terminals[sessionId] != nil
    }

    /// The session's terminal view if it has been created, without starting one.
    func existingTerminal(for sessionId: UUID) -> ClickThroughTerminalView? {
        terminals[sessionId] as? ClickThroughTerminalView
    }

    /// - Parameter claudeConfigDir: Claude Code config directory for this tab's group
    ///   (its own login), or nil for the default one. Fixed for the life of the shell.
    /// - Parameter claudeSession: The conversation that was open in this tab, to be resumed.
    func terminal(for sessionId: UUID, workingDirectory: String, launchClaude: Bool = true, claudeConfigDir: String? = nil, claudeSession: ClaudeSessionRecord? = nil) -> LocalProcessTerminalView {
        if let existing = terminals[sessionId] {
            return existing
        }

        let terminal = ClickThroughTerminalView(frame: NSRect(x: 0, y: 0, width: 720, height: 460))
        terminal.sessionId = sessionId
        terminal.processDelegate = self

        // Match macOS Terminal default font size
        terminal.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        terminal.nativeBackgroundColor = NSColor(white: 0.1, alpha: 1.0)
        terminal.nativeForegroundColor = NSColor(white: 0.9, alpha: 1.0)
        // SwiftTerm defaults this to true on Big Sur+, which forces the layer's
        // contentsFormat to RGBA8Uint so AppKit only repaints the changed rows.
        // That relies on the layer keeping its previous pixels; after the panel
        // is hidden or occluded (switching apps) the backing store can be
        // discarded, and every partial repaint then shows black until a full
        // redraw (click) or a new backing store (resize). Always repaint fully.
        terminal.disableFullRedrawOnAnyChanges = false
        // Turned back on only while a program requests mouse events; see syncMouseReporting().
        terminal.allowMouseReporting = false
        // SwiftTerm keeps 500 lines by default, which a single Claude Code reply can
        // exceed; scrolled-up reading positions only hold while the text is still there.
        terminal.changeScrollback(5_000)

        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let environment = buildEnvironment(claudeConfigDir: claudeConfigDir)

        Log.info("Starting terminal for session \(sessionId) in \(workingDirectory) (shell: \(shell), claude config: \(claudeConfigDir ?? "default"))", category: "terminal")
        terminal.startProcess(
            executable: shell,
            args: ["--login"],
            environment: environment,
            execName: "-" + (shell as NSString).lastPathComponent
        )

        let resumed = SettingsManager.shared.claudeIntegrationEnabled ? claudeSession : nil
        var directory = workingDirectory
        if let resumed, FileManager.default.fileExists(atPath: resumed.directory) {
            directory = resumed.directory
        }
        // Fall back to home if the persisted directory is empty or has since disappeared.
        if directory.isEmpty || !FileManager.default.fileExists(atPath: directory) {
            Log.warning("Working directory '\(directory)' for session \(sessionId) is unavailable, using home", category: "terminal")
            directory = NSHomeDirectory()
        }

        // cd to working directory, then resume the tab's conversation. Without one, launch
        // claude only if CLAUDE.md exists and integration is enabled.
        let escapedDir = shellEscape(directory)
        let hasClaude = launchClaude && SettingsManager.shared.claudeIntegrationEnabled && FileManager.default.fileExists(atPath: (directory as NSString).appendingPathComponent("CLAUDE.md"))
        // Report once right after the cd: when claude launches in the same command
        // line, no prompt (and so no precmd) is shown until claude exits.
        var command = cwdReportingHook(for: shell) + "cd \(escapedDir) && __notchy_cwd 2>/dev/null; clear"
        if let resumed {
            let launch = ClaudeSessionTracker.launchCommand(for: resumed, configDir: claudeConfigDir)
            Log.info("Session \(sessionId) had claude open, running: \(launch)", category: "terminal")
            command += " && \(launch)"
            awaitingClaude[sessionId] = Date()
        } else if hasClaude {
            command += " && claude"
        }
        terminal.send(txt: command + "\r")

        terminals[sessionId] = terminal
        return terminal
    }

    // MARK: - LocalProcessTerminalViewDelegate

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {
        guard let id = (source as? ClickThroughTerminalView)?.sessionId else { return }
        RemoteAccess.shared.terminalResized(in: id)
    }

    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}

    /// Called when the shell reports its working directory via OSC 7 (see `cwdReportingHook`).
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        guard let payload = directory,
              let terminal = source as? ClickThroughTerminalView,
              let sessionId = terminal.sessionId,
              let path = Self.path(fromOSC7Payload: payload) else { return }
        DispatchQueue.main.async {
            SessionStore.shared.updateWorkingDirectory(sessionId, directory: path)
        }
    }

    /// OSC 7 carries a `file://host/path` URL. Accept both percent-encoded and raw paths.
    static func path(fromOSC7Payload payload: String) -> String? {
        var text = payload
        if text.hasPrefix("file://") {
            text.removeFirst("file://".count)
            // Drop the host component; the path starts at the first slash.
            if let slash = text.firstIndex(of: "/") {
                text = String(text[slash...])
            } else {
                return nil
            }
        }
        let path = text.removingPercentEncoding ?? text
        guard path.hasPrefix("/") else { return nil }
        return path
    }

    /// Shell snippet that makes the shell announce its working directory with
    /// OSC 7, the same mechanism Terminal.app and iTerm2 use. Plain login shells
    /// spawned by Notchy don't do this on their own, so persisted tabs would
    /// otherwise never learn where the user `cd`-ed to.
    ///
    /// The report is attached to the prompt (precmd / PROMPT_COMMAND), not to
    /// `cd`. A chpwd hook also fires inside command substitutions such as
    /// `dir=$(cd "$WORKSPACE" && ls | fzf)`, where its output would be captured
    /// into the variable and corrupt user scripts.
    private func cwdReportingHook(for shell: String) -> String {
        let report = #"printf '\033]7;file://%s%s\007' "${HOST:-localhost}" "$PWD""#
        switch (shell as NSString).lastPathComponent {
        case "zsh":
            return "__notchy_cwd() { \(report); }; autoload -Uz add-zsh-hook && add-zsh-hook precmd __notchy_cwd; "
        case "bash":
            return "__notchy_cwd() { \(report); }; PROMPT_COMMAND=\"__notchy_cwd${PROMPT_COMMAND:+;$PROMPT_COMMAND}\"; "
        default:
            return ""
        }
    }

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        let id = (source as? ClickThroughTerminalView)?.sessionId.map(\.uuidString) ?? "unknown"
        Log.info("Shell process exited for session \(id) with code \(exitCode.map(String.init) ?? "nil")", category: "terminal")
        if let sessionId = (source as? ClickThroughTerminalView)?.sessionId {
            RemoteAccess.shared.terminalExited(in: sessionId)
        }
    }

    /// Returns the visible text from a terminal's buffer
    func visibleText(for sessionId: UUID) -> String? {
        guard let terminal = terminals[sessionId] as? ClickThroughTerminalView else { return nil }
        return terminal.extractVisibleText()
    }

    func destroyTerminal(for sessionId: UUID) {
        if let terminal = terminals[sessionId] {
            Log.info("Destroying terminal for session \(sessionId)", category: "terminal")
            // End the shell (and the claude inside it) now instead of whenever the view
            // is released: a tab restarted into another group must not leave a session
            // running under the previous account.
            if terminal.process?.running == true {
                terminal.terminate()
            }
        }
        terminals.removeValue(forKey: sessionId)
        awaitingClaude.removeValue(forKey: sessionId)
    }

    private func buildEnvironment(claudeConfigDir: String?) -> [String] {
        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        env["TERM_PROGRAM"] = "Notchy"

        // If Notchy itself was launched from inside a Claude Code session (e.g.
        // `open` from a Claude-driven shell), it inherits that session's
        // variables. Passing them on makes every `claude` started in a Notchy tab
        // believe it is a child session, which disables transcript saving and
        // breaks `claude --resume`. Sessions in Notchy tabs are always top-level.
        for key in env.keys where key.hasPrefix("CLAUDE") {
            env.removeValue(forKey: key)
        }

        // Tabs in a group with its own login get that group's config directory.
        if let claudeConfigDir {
            ClaudeProfiles.prepare(claudeConfigDir)
            env["CLAUDE_CONFIG_DIR"] = claudeConfigDir
        }
        return env.map { "\($0.key)=\($0.value)" }
    }

    private func shellEscape(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
