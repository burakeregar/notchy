import AppKit
import SwiftTerm

/// Connects `RemoteServer` to Notchy's real tabs and terminals.
final class NotchyRemoteHost: RemoteHost {
    weak var server: RemoteServer?

    private var store: SessionStore { .shared }
    private var terminals: TerminalManager { .shared }

    private func view(_ tab: UUID) -> ClickThroughTerminalView? {
        terminals.existingTerminal(for: tab)
    }

    // MARK: - State

    func remoteTabs() -> [RemoteTab] {
        store.sessions.map { session in
            let view = view(session.id)
            let status = Self.statusName(session.terminalStatus)
            var lastLine = ""
            var replies: [RemoteQuickReply] = []
            if let view {
                lastLine = Self.lastLine(of: view.extractVisibleText())
                if session.terminalStatus == .waitingForInput {
                    replies = Self.quickReplies(in: view.extractFullVisibleText())
                }
            }
            return RemoteTab(
                id: session.id,
                name: session.projectName,
                groupId: session.groupId,
                path: session.workingDirectory,
                status: status,
                workingStartedAt: session.workingStartedAt?.timeIntervalSince1970,
                lastUsedAt: session.lastUsedAt?.timeIntervalSince1970,
                hasUnseenUpdate: session.hasUnseenUpdate,
                hasStarted: session.hasStarted && view != nil,
                lastLine: lastLine,
                isSelected: store.activeSessionId == session.id,
                quickReplies: replies,
                controller: "mac"
            )
        }
    }

    func remoteGroups() -> [RemoteGroup] {
        store.groups.map {
            RemoteGroup(id: $0.id, name: $0.name, color: $0.color.rawValue, isCollapsed: $0.isCollapsed, usesSeparateLogin: $0.usesSeparateLogin)
        }
    }

    func remoteMacState() -> RemoteMacState {
        let ready = RemoteReady.shared
        let keepAwake = KeepAwake.shared
        let build = server?.mobileBuildInfo()
        return RemoteMacState(
            name: Host.current().localizedName ?? "Mac",
            notchyVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?",
            keepAwake: keepAwake.isActive ? RemoteKeepAwake(endsAt: keepAwake.endsAt?.timeIntervalSince1970) : nil,
            remoteReady: ready.isOn,
            lidClosedModeActive: ready.lidClosedModeActive,
            lidHelperInstalled: ready.helperInstalled,
            onACPower: ready.power.onAC,
            batteryPercent: ready.power.batteryPercent,
            charging: ready.power.charging,
            lidClosed: ready.power.lidClosed,
            thermalState: RemoteReady.thermalDescription,
            userIdleSeconds: remoteUserIdleSeconds(),
            otherClients: [],
            mobileBuildExpiresAt: build?.expiresAt,
            mobileBuildVersion: build.map { [$0.version, $0.build.map { "(\($0))" }].compactMap { $0 }.joined(separator: " ") },
            accountName: NSUserName()
        )
    }

    func remoteTabExists(_ tab: UUID) -> Bool {
        store.sessions.contains { $0.id == tab }
    }

    // MARK: - Terminals

    func remoteEnsureStarted(_ tab: UUID) -> Bool {
        guard let session = store.sessions.first(where: { $0.id == tab }) else { return false }
        if view(tab) != nil { return true }
        store.startSessionIfNeeded(tab)
        // Same parameters as PanelContentView, so the tab behaves as if it had been opened on the Mac
        // (including resuming its Claude conversation).
        _ = terminals.terminal(
            for: tab,
            workingDirectory: session.workingDirectory,
            launchClaude: session.projectPath != nil,
            claudeConfigDir: store.claudeConfigDir(for: session),
            claudeSession: session.claudeSession
        )
        Log.info("Started terminal for tab \(tab) from a remote client", category: "remote")
        return true
    }

    func remoteSnapshot(_ tab: UUID) -> (cols: Int, rows: Int, data: String)? {
        guard let view = view(tab) else { return nil }
        return TerminalSnapshot.make(view)
    }

    func remoteApplyGrid(_ tab: UUID, cols: Int?, rows: Int?) {
        guard let view = view(tab) else { return }
        if let cols, let rows {
            view.remoteGrid = (cols, rows)
        } else {
            view.remoteGrid = nil
        }
    }

    func remoteInput(_ tab: UUID, data: Data) {
        guard let view = view(tab) else { return }
        view.send(data: ArraySlice([UInt8](data)))
        store.recordUse(of: tab)
    }

    func remoteAttachImage(_ tab: UUID, data: Data, fileExtension: String) -> String? {
        guard let view = view(tab) else { return "That tab has no terminal." }
        let url: URL
        do {
            url = try RemoteImages.save(data, fileExtension: fileExtension)
        } catch {
            Log.warning("Couldn't save an image from a remote client: \(error.localizedDescription)", category: "remote")
            return "The Mac couldn't save the image."
        }
        // Pasted like a dropped file, so Claude Code sees one paste and makes it an attachment.
        var text = RemoteImages.pasteText(for: url.path)
        if view.getTerminal().bracketedPasteMode { text = "\u{1b}[200~" + text + "\u{1b}[201~" }
        view.send(txt: text)
        store.recordUse(of: tab)
        return nil
    }

    func remoteCreateTab(groupId: UUID?) {
        store.createQuickSession(inGroup: groupId)
    }

    func remoteCloseTab(_ tab: UUID) {
        guard remoteTabExists(tab) else { return }
        Log.info("Closing tab \(tab) from a remote client", category: "remote")
        store.closeSession(tab)
    }

    func remoteSelectTab(_ tab: UUID) {
        guard remoteTabExists(tab) else { return }
        store.selectSession(tab)
    }

    func remoteSetKeepAwake(_ value: String) {
        switch value {
        case "off": KeepAwake.shared.stop()
        case "on": KeepAwake.shared.start(.untilStopped)
        default:
            if let hours = Int(value), (1...24).contains(hours) { KeepAwake.shared.start(.hours(hours)) }
        }
    }

    func remoteSetRemoteReady(_ on: Bool) {
        RemoteReady.shared.setOn(on)
    }

    func remoteUserIdleSeconds() -> Double {
        guard let anyInput = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
    }

    func remoteControllerChanged(_ tab: UUID, deviceName: String?) {
        view(tab)?.remoteControllerName = deviceName
    }

    func remoteClientsChanged() {
        NotificationCenter.default.post(name: .NotchyRemoteClientsChanged, object: nil)
    }

    // MARK: - Helpers

    static func statusName(_ status: TerminalStatus) -> String {
        switch status {
        case .idle: return "idle"
        case .working: return "working"
        case .waitingForInput: return "waitingForInput"
        case .interrupted: return "interrupted"
        case .taskCompleted: return "taskCompleted"
        }
    }

    static func lastLine(of text: String?) -> String {
        guard let text else { return "" }
        let line = text.split(separator: "\n").last.map(String.init) ?? ""
        return String(line.trimmingCharacters(in: .whitespaces).prefix(200))
    }

    /// Numbered choices in a Claude Code menu: consecutive "1. …", "2. …" lines, one of
    /// them marked with the ❯ selection cursor (which a numbered list in a reply never has).
    static func quickReplies(in text: String?) -> [RemoteQuickReply] {
        guard let text else { return [] }
        let pattern = #"^[\s│┃|]*(❯|›|>)?\s*([1-9])\.\s+(.+?)[\s│┃|]*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        var runs: [[RemoteQuickReply]] = []
        var current: [RemoteQuickReply] = []
        var currentHasCursor = false
        var runsHaveCursor: [Bool] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            let range = NSRange(line.startIndex..., in: line)
            if let match = regex.firstMatch(in: line, range: range),
               let numberRange = Range(match.range(at: 2), in: line),
               let labelRange = Range(match.range(at: 3), in: line) {
                let number = Int(line[numberRange]) ?? 0
                let hasCursor = match.range(at: 1).location != NSNotFound
                if number == current.count + 1 {
                    current.append(RemoteQuickReply(key: String(number), label: String(line[labelRange]), isDefault: hasCursor))
                    currentHasCursor = currentHasCursor || hasCursor
                    continue
                }
                if number == 1 {
                    if !current.isEmpty { runs.append(current); runsHaveCursor.append(currentHasCursor) }
                    current = [RemoteQuickReply(key: "1", label: String(line[labelRange]), isDefault: hasCursor)]
                    currentHasCursor = hasCursor
                    continue
                }
            } else if !current.isEmpty, line.trimmingCharacters(in: .whitespaces).isEmpty == false,
                      current.count >= 1, line.hasPrefix("     ") {
                // A wrapped option label: keep the run going.
                continue
            }
            if !current.isEmpty { runs.append(current); runsHaveCursor.append(currentHasCursor) }
            current = []
            currentHasCursor = false
        }
        if !current.isEmpty { runs.append(current); runsHaveCursor.append(currentHasCursor) }
        // The last menu on screen that has a cursor and at least two options.
        for (run, hasCursor) in zip(runs, runsHaveCursor).reversed() where hasCursor && run.count >= 2 {
            return run
        }
        return []
    }
}

extension Notification.Name {
    static let NotchyRemoteClientsChanged = Notification.Name("NotchyRemoteClientsChanged")
}

/// Turns a SwiftTerm buffer into ANSI text that recreates it in another emulator of the same size.
enum TerminalSnapshot {
    static let scrollbackLines = 1_000

    static func make(_ view: ClickThroughTerminalView) -> (cols: Int, rows: Int, data: String) {
        let terminal = view.getTerminal()
        let cols = terminal.cols, rows = terminal.rows
        var out = "\u{1b}c" // reset

        let top = view.linesTop()
        // The last line that exists: the screen is the `rows` lines ending there.
        var lo = top + rows - 1, hi = top + 20_000
        if terminal.getScrollInvariantLine(row: lo) == nil { lo = top }
        while terminal.getScrollInvariantLine(row: hi) != nil { hi *= 2 }
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if terminal.getScrollInvariantLine(row: mid) != nil { lo = mid } else { hi = mid }
        }
        let end = lo + 1
        let screenStart = max(top, end - rows)
        let alternate = terminal.isCurrentBufferAlternate
        let start = alternate ? screenStart : max(top, screenStart - scrollbackLines)
        if alternate { out += "\u{1b}[?1049h\u{1b}[H\u{1b}[2J" }

        var current = Attribute.empty
        var first = true
        for row in start..<end {
            guard let line = terminal.getScrollInvariantLine(row: row) else { continue }
            if !first { out += "\r\n" }
            first = false
            out += serialize(line, cols: cols, current: &current)
        }
        out += "\u{1b}[0m"
        let buffer = terminal.buffer
        out += "\u{1b}[\(buffer.y + 1);\(buffer.x + 1)H"
        if terminal.bracketedPasteMode { out += "\u{1b}[?2004h" }
        if terminal.applicationCursor { out += "\u{1b}[?1h" }
        if cursorHidden(terminal) { out += "\u{1b}[?25l" }
        return (cols, rows, out)
    }

    private static func cursorHidden(_ terminal: Terminal) -> Bool {
        Mirror(reflecting: terminal).children.first { $0.label == "cursorHidden" }?.value as? Bool ?? false
    }

    private static func isBlank(_ cell: CharData) -> Bool {
        let ch = cell.getCharacter()
        let attribute = cell.attribute
        return (ch == " " || ch == "\u{0}") && isDefaultBackground(attribute.bg) && !attribute.style.contains(.inverse)
    }

    private static func isDefaultBackground(_ color: Attribute.Color) -> Bool {
        color == .defaultColor || color == .defaultInvertedColor
    }

    private static func serialize(_ line: BufferLine, cols: Int, current: inout Attribute) -> String {
        let count = min(cols, line.count)
        var last = -1
        for col in stride(from: count - 1, through: 0, by: -1) where !isBlank(line[col]) {
            last = col
            break
        }
        guard last >= 0 else { return "" }
        var text = ""
        var col = 0
        while col <= last {
            let cell = line[col]
            if cell.width == 0 { col += 1; continue }
            if cell.attribute != current {
                text += sgr(cell.attribute)
                current = cell.attribute
            }
            let ch = cell.getCharacter()
            text.append(ch == "\u{0}" ? " " : ch)
            col += max(1, Int(cell.width))
        }
        // End each line with default colors, so the "\r\n" doesn't paint a background.
        if !isDefaultBackground(current.bg) || current.style.contains(.inverse) {
            text += "\u{1b}[0m"
            current = Attribute.empty
        }
        return text
    }

    private static func sgr(_ attribute: Attribute) -> String {
        var parts = ["0"]
        let style = attribute.style
        if style.contains(.bold) { parts.append("1") }
        if style.contains(.dim) { parts.append("2") }
        if style.contains(.italic) { parts.append("3") }
        if style.contains(.underline) { parts.append("4") }
        if style.contains(.blink) { parts.append("5") }
        if style.contains(.inverse) { parts.append("7") }
        if style.contains(.invisible) { parts.append("8") }
        if style.contains(.crossedOut) { parts.append("9") }
        parts += color(attribute.fg, base: 30, bright: 90, extended: 38)
        parts += color(attribute.bg, base: 40, bright: 100, extended: 48)
        return "\u{1b}[" + parts.joined(separator: ";") + "m"
    }

    private static func color(_ color: Attribute.Color, base: Int, bright: Int, extended: Int) -> [String] {
        switch color {
        case .ansi256(let code):
            if code < 8 { return [String(base + Int(code))] }
            if code < 16 { return [String(bright + Int(code) - 8)] }
            return [String(extended), "5", String(code)]
        case .trueColor(let r, let g, let b):
            return [String(extended), "2", String(r), String(g), String(b)]
        case .defaultColor, .defaultInvertedColor:
            return []
        }
    }
}
