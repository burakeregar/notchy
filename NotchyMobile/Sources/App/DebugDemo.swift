#if DEBUG
import Foundation

/// Launch with `-demo` (Debug builds only) to see the UI without a Mac: a fake paired Mac
/// with tabs, and a terminal snapshot when a tab is opened. Add `-showPairing` to open the
/// pairing sheet at launch.
enum DebugDemo {
    static var isEnabled: Bool { ProcessInfo.processInfo.arguments.contains("-demo") }
    static var showsPairing: Bool { ProcessInfo.processInfo.arguments.contains("-showPairing") }
    static let pairingId = UUID(uuidString: "00000000-0000-0000-0000-00000000DE30")!
    static let deviceId = "demo-device"

    /// `-autoPair http://127.0.0.1:<port>/pair#CODE` pairs with a development Notchy on this
    /// Mac's loopback (simulator only; plain http) and opens its first tab when the state arrives.
    static var autoPairURL: URL? {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "-autoPair"), index + 1 < args.count,
              let url = URL(string: args[index + 1]), url.host == "127.0.0.1" else { return nil }
        return url
    }

    static func autoPair() async -> Pairing? {
        guard let url = autoPairURL, let code = url.fragment,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.path = ""
        components.fragment = nil
        guard let base = components.url else { return nil }
        if let existing = PairingStore.shared.pairings.first(where: { $0.baseURL == base && !$0.revoked }) { return existing }
        do {
            let pairing = try await PairingClient.pair(target: base, code: code, replacing: nil)
            ConnectionManager.shared.add(pairing)
            return pairing
        } catch {
            print("autoPair failed: \(error)")
            return nil
        }
    }

    static func install() {
        guard isEnabled, PairingStore.shared.pairing(pairingId) == nil else { return }
        PairingStore.shared.upsert(Pairing(
            id: pairingId,
            macName: "Studio MacBook Pro",
            baseURL: URL(string: "https://studio.tail1234.ts.net:8443")!,
            deviceId: deviceId,
            keyKind: .software,
            keyReference: "demo",
            ownerLogin: "owner@example.com",
            pairedAt: Date(),
            revoked: false,
            wakeRelayURL: nil
        ))
    }

    /// `-demoScreen tabs|terminal|controls` opens that screen at launch.
    static var initialPath: [Route]? {
        guard isEnabled else { return nil }
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "-demoScreen"), index + 1 < args.count else { return nil }
        let firstTab = tabs[0].id
        switch args[index + 1] {
        case "tabs": return [.mac(pairingId)]
        case "terminal": return [.mac(pairingId), .terminal(mac: pairingId, tab: firstTab)]
        case "controls": return [.mac(pairingId), .controls(pairingId)]
        default: return nil
        }
    }

    static let groupId = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!

    static var groups: [RemoteGroup] {
        [RemoteGroup(id: groupId, name: "Client work", color: "purple", isCollapsed: false, usesSeparateLogin: true)]
    }

    static var tabs: [RemoteTab] {
        let now = Date().timeIntervalSince1970
        func tab(_ n: Int, _ name: String, group: UUID?, status: String, line: String, started: Bool = true,
                 working: Double? = nil, unseen: Bool = false, selected: Bool = false,
                 replies: [RemoteQuickReply] = []) -> RemoteTab {
            RemoteTab(id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", n))!,
                      name: name, groupId: group, path: "/Users/me/Projects/\(name)", status: status,
                      workingStartedAt: working, lastUsedAt: now - 60, hasUnseenUpdate: unseen,
                      hasStarted: started, lastLine: line, isSelected: selected,
                      quickReplies: replies, controller: "mac")
        }
        return [
            tab(1, "notchy", group: nil, status: "working", line: "✻ Reading TerminalManager.swift…", working: now - 192, selected: true),
            tab(2, "website", group: nil, status: "waitingForInput",
                line: "Do you want to make this edit to index.html?",
                replies: [RemoteQuickReply(key: "1", label: "Yes", isDefault: true),
                          RemoteQuickReply(key: "2", label: "Yes, don't ask again", isDefault: false),
                          RemoteQuickReply(key: "3", label: "No", isDefault: false)]),
            tab(3, "api-server", group: nil, status: "taskCompleted", line: "All 48 tests passed.", unseen: true),
            tab(4, "billing", group: groupId, status: "interrupted", line: "Interrupted by user"),
            tab(5, "mobile-app", group: groupId, status: "idle", line: "", started: false),
        ]
    }

    static var mac: RemoteMacState {
        RemoteMacState(name: "Studio MacBook Pro", notchyVersion: "1.4", keepAwake: RemoteKeepAwake(endsAt: Date().timeIntervalSince1970 + 7400),
                       remoteReady: true, lidClosedModeActive: true, lidHelperInstalled: true,
                       onACPower: true, batteryPercent: 82, charging: true, lidClosed: false,
                       thermalState: "nominal", userIdleSeconds: 1500, otherClients: ["Safari on iPad"],
                       mobileBuildExpiresAt: Date().timeIntervalSince1970 + 300 * 86400, mobileBuildVersion: "1.0 (202701011200)")
    }

    static func snapshot(tab: UUID) -> ServerMessage {
        let cols = 100, rows = 30
        let esc = "\u{1b}["
        var lines: [String] = []
        lines.append("\(esc)38;5;208m✻\(esc)0m \(esc)1mWelcome to Claude Code\(esc)0m")
        lines.append("")
        lines.append("\(esc)2m> \(esc)0mAdd remote access from the iPhone")
        lines.append("")
        lines.append("\(esc)38;5;208m⏺\(esc)0m I'll read the terminal manager first.")
        lines.append("")
        lines.append("\(esc)38;5;208m⏺\(esc)0m \(esc)1mRead\(esc)0m(Notchy/TerminalManager.swift)")
        lines.append("  ⎿  Read 412 lines")
        lines.append("")
        lines.append("\(esc)38;5;208m⏺\(esc)0m \(esc)1mUpdate\(esc)0m(Notchy/Remote/RemoteServer.swift)")
        lines.append("  ⎿  Updated with \(esc)32m38 additions\(esc)0m and \(esc)31m4 removals\(esc)0m")
        for i in 0..<8 {
            lines.append("      \(esc)2m\(120 + i)\(esc)0m \(esc)32m+\(esc)0m    let listener = try NWListener(using: .tcp, on: port)  // line \(i)")
        }
        lines.append("")
        lines.append("\(esc)38;5;208m✻ Thinking…\(esc)0m \(esc)2m(3m 12s · ↓ 4.2k tokens · esc to interrupt)\(esc)0m")
        lines.append("")
        lines.append("\(esc)2m" + String(repeating: "─", count: cols) + "\(esc)0m")
        lines.append("> ")
        lines.append("\(esc)2m" + String(repeating: "─", count: cols) + "\(esc)0m")
        lines.append("  \(esc)2m? for shortcuts\(esc)0m")
        var message = ServerMessage(type: "terminal.snapshot")
        message.tab = tab
        message.cols = cols
        message.rows = rows
        message.mode = "view"
        message.controller = "mac"
        message.data = lines.joined(separator: "\r\n") + "\(esc)\(lines.count - 2);3H"
        return message
    }
}
#endif
