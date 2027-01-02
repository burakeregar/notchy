import Foundation

// Shared between Notchy (macOS) and NotchyMobile (iOS). The web client in
// RemoteWeb.bundle speaks the same protocol; keep docs/remote-protocol.md in step.

nonisolated enum RemoteProtocol {
    /// Bumped on incompatible changes. The server accepts `minimumVersion...version`.
    static let version = 1
    static let minimumVersion = 1
    static let defaultPort = 8443

    /// What a client signs to prove it holds its device key:
    /// `notchy-remote-v1\n<nonce>\n<deviceId>\n<host>` as UTF-8, ECDSA P-256 with SHA-256,
    /// signature in raw r‖s form (64 bytes), base64-encoded.
    static func challengeMessage(nonce: String, deviceId: String, host: String) -> Data {
        Data("notchy-remote-v1\n\(nonce)\n\(deviceId)\n\(host)".utf8)
    }

    /// What the Mac signs with its identity key to prove itself to a client that sent
    /// `clientNonce` in `hello`. `outcome` is `challenge:<nonce>` or `unknown_device`.
    static func serverProofMessage(clientNonce: String, host: String, outcome: String) -> Data {
        Data("notchy-remote-v1-server\n\(clientNonce)\n\(host)\n\(outcome)".utf8)
    }

    /// Pairing codes: 10 Crockford base32 characters, shown as XXXXX-XXXXX.
    static let pairingAlphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    /// Uppercases, drops separators and maps look-alike letters (O→0, I/L→1).
    static func normalizePairingCode(_ raw: String) -> String {
        var result = ""
        for ch in raw.uppercased() {
            switch ch {
            case "-", " ", "_": continue
            case "O": result.append("0")
            case "I", "L": result.append("1")
            default: result.append(ch)
            }
        }
        return result
    }

    static func formatPairingCode(_ code: String) -> String {
        guard code.count == 10 else { return code }
        return String(code.prefix(5)) + "-" + String(code.suffix(5))
    }

    /// Binary frames carry terminal bytes: the tab's UUID as 16 raw bytes, then the payload.
    static func binaryFrame(tab: UUID, payload: Data) -> Data {
        var data = Data(count: 16)
        let u = tab.uuid
        data.withUnsafeMutableBytes { raw in
            let bytes = [u.0, u.1, u.2, u.3, u.4, u.5, u.6, u.7, u.8, u.9, u.10, u.11, u.12, u.13, u.14, u.15]
            for (i, b) in bytes.enumerated() { raw[i] = b }
        }
        data.append(payload)
        return data
    }

    /// True when the input is nothing but replies a terminal emulator sends on its own
    /// (device attributes, cursor position, mode and color reports, focus in/out). A
    /// client's emulator answering the program's queries must not count as typing.
    static func isTerminalReport(_ data: Data) -> Bool {
        guard let text = String(data: data, encoding: .utf8), text.hasPrefix("\u{1b}") else { return false }
        let pattern = #"^(?:\x1b\[[?>=]?[0-9;]*[cRn]|\x1b\[[0-9;?]*\$y|\x1b\[[IO]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1bP[^\x1b]*\x1b\\)+$"#
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    // MARK: Screen sharing

    /// Binary frames of the screen stream use this id where terminal frames put a tab id.
    static let screenStreamId = UUID(uuidString: "5C2EE000-0000-4000-8000-000000000001")!

    /// Screen payload kinds. A payload is `kind` (1 byte), `flags` (1 byte), the
    /// presentation time in microseconds (8 bytes, big-endian), then the data.
    enum ScreenPayloadKind: UInt8, Sendable {
        /// H.264 parameter sets (SPS, then PPS), each as a 2-byte big-endian length and its bytes.
        case parameterSets = 1
        /// One H.264 access unit in AVCC form (4-byte big-endian length before each NAL unit).
        case frame = 2
    }

    /// `flags` bit 0: the frame is a keyframe (decodable without earlier frames).
    static let screenKeyframeFlag: UInt8 = 1

    static func screenFrame(kind: ScreenPayloadKind, flags: UInt8, time: UInt64, data: Data) -> Data {
        var payload = Data(capacity: 10 + data.count)
        payload.append(kind.rawValue)
        payload.append(flags)
        withUnsafeBytes(of: time.bigEndian) { payload.append(contentsOf: $0) }
        payload.append(data)
        return binaryFrame(tab: screenStreamId, payload: payload)
    }

    static func parseScreenPayload(_ payload: Data) -> (kind: ScreenPayloadKind, flags: UInt8, time: UInt64, data: Data)? {
        guard payload.count >= 10, let kind = ScreenPayloadKind(rawValue: payload[payload.startIndex]) else { return nil }
        let flags = payload[payload.startIndex + 1]
        var time: UInt64 = 0
        for byte in payload[(payload.startIndex + 2)..<(payload.startIndex + 10)] { time = time << 8 | UInt64(byte) }
        return (kind, flags, time, payload.subdata(in: (payload.startIndex + 10)..<payload.endIndex))
    }

    /// Parameter sets packed as in `ScreenPayloadKind.parameterSets`.
    static func packParameterSets(_ sets: [Data]) -> Data {
        var data = Data()
        for set in sets {
            data.append(UInt8(set.count >> 8 & 0xFF))
            data.append(UInt8(set.count & 0xFF))
            data.append(set)
        }
        return data
    }

    static func unpackParameterSets(_ data: Data) -> [Data] {
        var sets: [Data] = []
        var index = data.startIndex
        while index + 2 <= data.endIndex {
            let length = Int(data[index]) << 8 | Int(data[index + 1])
            index += 2
            guard index + length <= data.endIndex else { break }
            sets.append(data.subdata(in: index..<(index + length)))
            index += length
        }
        return sets
    }

    static func parseBinaryFrame(_ data: Data) -> (tab: UUID, payload: Data)? {
        guard data.count >= 16 else { return nil }
        let b = [UInt8](data.prefix(16))
        let uuid = UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
        return (uuid, data.subdata(in: data.startIndex + 16 ..< data.endIndex))
    }
}

/// `TerminalStatus` as a string: idle, working, waitingForInput, interrupted, taskCompleted.
nonisolated struct RemoteTab: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var name: String
    var groupId: UUID?
    /// The tab's working directory.
    var path: String
    var status: String
    /// Seconds since 1970 (all dates in the protocol are).
    var workingStartedAt: Double?
    var lastUsedAt: Double?
    var hasUnseenUpdate: Bool
    /// False for a restored tab whose terminal hasn't started yet (`tab.start` starts it).
    var hasStarted: Bool
    /// The last non-blank line above Claude's prompt box, for the tab list.
    var lastLine: String
    /// Selected in the Mac panel.
    var isSelected: Bool
    /// Numbered choices Claude is showing (permission prompts and similar menus).
    var quickReplies: [RemoteQuickReply]
    /// Who sizes this tab's terminal: "mac" or the device id of the phone in control.
    var controller: String
    /// Name of the device in control, when it isn't the Mac.
    var controllerName: String? = nil
}

nonisolated struct RemoteQuickReply: Codable, Equatable, Sendable {
    /// Bytes to send as input, e.g. "1".
    var key: String
    var label: String
    var isDefault: Bool
}

nonisolated struct RemoteGroup: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var name: String
    /// blue, purple, pink, red, orange, yellow or cyan.
    var color: String
    var isCollapsed: Bool
    var usesSeparateLogin: Bool
}

nonisolated struct RemoteMacState: Codable, Equatable, Sendable {
    var name: String
    var notchyVersion: String
    /// Keep Awake from the status item menu: nil when off.
    var keepAwake: RemoteKeepAwake?
    var remoteReady: Bool
    /// True while `pmset disablesleep` is set (lid can be closed without sleeping).
    var lidClosedModeActive: Bool
    var lidHelperInstalled: Bool
    var onACPower: Bool?
    var batteryPercent: Int?
    var charging: Bool?
    var lidClosed: Bool?
    /// nominal, fair, serious or critical.
    var thermalState: String
    /// Seconds since the last keyboard or mouse input on the Mac.
    var userIdleSeconds: Double
    /// Other remote devices connected right now (names), this one excluded.
    var otherClients: [String]
    /// Expiry of the iOS build Notchy serves at /install, if any.
    var mobileBuildExpiresAt: Double?
    var mobileBuildVersion: String?
    /// The Mac account's short name, to fill in the iPhone app's Screen Sharing sign-in.
    var accountName: String?
}

nonisolated struct RemoteKeepAwake: Codable, Equatable, Sendable {
    /// Nil for "until stopped".
    var endsAt: Double?
}

/// screen.started: what the stream shows.
nonisolated struct RemoteScreenInfo: Codable, Equatable, Sendable {
    /// Size of the video in pixels.
    var width: Int
    var height: Int
    /// Size of the captured display in points (what input coordinates map onto).
    var pointWidth: Double
    var pointHeight: Double
    var displayName: String?
}

/// screen.state: things the phone should show over the picture.
nonisolated struct RemoteScreenState: Codable, Equatable, Sendable {
    /// The Mac shows the lock screen or login window; synthetic input can't unlock it.
    var locked: Bool
    /// Notchy has the Accessibility permission, so clicks and keys work.
    var canControl: Bool
    /// Names of the devices watching the screen.
    var viewers: [String]
}

/// screen.input: one pointer or keyboard action. Coordinates are fractions (0...1) of the
/// display, from its top-left corner.
nonisolated struct RemoteScreenInput: Codable, Equatable, Sendable {
    /// move, down, up, click, scroll, key or text.
    var kind: String
    var x: Double?
    var y: Double?
    /// left (default) or right.
    var button: String?
    /// click and down: 1 for a single click, 2 for the second click of a double click.
    var clickCount: Int?
    /// scroll: points to scroll, positive dy scrolls content down (like a trackpad
    /// swipe up), positive dx scrolls content right.
    var dx: Double?
    var dy: Double?
    /// key: a named key (return, tab, escape, delete, forwardDelete, space, up, down, left,
    /// right, home, end, pageUp, pageDown, f1…f12) or a single character.
    var key: String?
    /// key and click: any of command, shift, option, control.
    var modifiers: [String]?
    /// text: typed as is.
    var text: String?

    init(kind: String) { self.kind = kind }
}

/// windows: one running app and its windows, for the window switcher.
nonisolated struct RemoteApp: Codable, Equatable, Identifiable, Sendable {
    var pid: Int32
    var name: String
    var bundleId: String?
    /// 64×64 PNG, base64.
    var icon: String?
    /// The app in front on the Mac.
    var isActive: Bool
    var isHidden: Bool
    var windows: [RemoteWindow]
    var id: Int32 { pid }
}

nonisolated struct RemoteWindow: Codable, Equatable, Identifiable, Sendable {
    /// Valid until the next `windows.list`.
    var id: String
    var title: String
    var minimized: Bool
}

/// Every JSON text frame from the server. Fields are filled depending on `type`.
nonisolated struct ServerMessage: Codable, Sendable {
    var type: String
    // challenge
    var nonce: String?
    var serverTime: Double?
    /// challenge, and error `unknown_device` during the handshake: the Mac's signature over
    /// `serverProofMessage`, when the hello carried a `clientNonce`.
    var serverSignature: String?
    // ready
    var deviceId: String?
    var deviceName: String?
    var scope: String?
    var protocolVersion: Int?
    // state
    var tabs: [RemoteTab]?
    var groups: [RemoteGroup]?
    var mac: RemoteMacState?
    // terminal.*
    var tab: UUID?
    var cols: Int?
    var rows: Int?
    /// terminal.snapshot: ANSI text that recreates the screen and recent scrollback.
    var data: String?
    /// "view" or "control" for this client.
    var mode: String?
    var controller: String?
    var controllerName: String?
    // screen.*
    var screen: RemoteScreenInfo?
    var screenState: RemoteScreenState?
    /// windows: running apps, most recently used first.
    var apps: [RemoteApp]?
    // install
    var url: String?
    var expiresAt: Double?
    // error
    var code: String?
    var message: String?

    init(type: String) { self.type = type }
}

/// Every JSON text frame from a client.
nonisolated struct ClientMessage: Codable, Sendable {
    var type: String
    // hello
    var deviceId: String?
    var protocolVersion: Int?
    var appVersion: String?
    var platform: String?
    // auth
    var signature: String?
    /// hello: random, base64; the Mac signs it with its identity key (see `serverProofMessage`).
    var clientNonce: String?
    // terminal.* / tab.*
    var tab: UUID?
    var cols: Int?
    var rows: Int?
    /// terminal.attach: "view", "control" or "auto".
    var mode: String?
    var groupId: UUID?
    // keepAwake.set: "off", "on" (until stopped) or hours as "1", "3", "5"
    var keepAwake: String?
    // remoteReady.set
    var on: Bool?
    // screen.start: largest video width wanted, frames per second, bitrate in kbit/s
    var maxWidth: Int?
    var fps: Int?
    var bitrate: Int?
    // screen.input
    var input: RemoteScreenInput?
    // windows.focus: a window from the last list, or an app by pid
    var windowId: String?
    var pid: Int32?
    // screen.action: missionControl, showDesktop or appWindows
    var action: String?
    // terminal.image: base64 of a JPEG or PNG for the tab's prompt
    var image: String?

    init(type: String) { self.type = type }
}

/// POST /v1/pair
nonisolated struct PairRequest: Codable, Sendable {
    var code: String
    /// Base64 of the P-256 public key in X9.63 form (65 bytes, 0x04‖X‖Y).
    var publicKey: String
    var deviceName: String
    /// "ios" or "web".
    var platform: String
    /// "full" or "view".
    var scope: String
}

nonisolated struct PairResponse: Codable, Sendable {
    var deviceId: String
    var macName: String
    var ownerLogin: String?
    /// The Mac's identity key (P-256, X9.63, base64). Pin it and check `serverSignature`.
    var macPublicKey: String?
}
