import Foundation

/// What the remote server needs from the app. `NotchyRemoteHost` implements it with
/// the real tabs and terminals; tests use a fake.
protocol RemoteHost: AnyObject {
    func remoteTabs() -> [RemoteTab]
    func remoteGroups() -> [RemoteGroup]
    /// `otherClients` is filled in by the server.
    func remoteMacState() -> RemoteMacState
    func remoteTabExists(_ tab: UUID) -> Bool
    /// Starts the tab's terminal if needed. Returns false if the tab doesn't exist.
    func remoteEnsureStarted(_ tab: UUID) -> Bool
    /// ANSI text that recreates the terminal, with its size. Nil if it has no terminal.
    func remoteSnapshot(_ tab: UUID) -> (cols: Int, rows: Int, data: String)?
    /// Resize the tab to a client's grid, or back to the Mac view's size when nil.
    func remoteApplyGrid(_ tab: UUID, cols: Int?, rows: Int?)
    func remoteInput(_ tab: UUID, data: Data)
    /// Saves an image (JPEG or PNG, checked) and pastes its path into the tab's prompt.
    /// Nil when done, else a message for the client.
    func remoteAttachImage(_ tab: UUID, data: Data, fileExtension: String) -> String?
    func remoteCreateTab(groupId: UUID?)
    /// Closes the tab like its close button on the Mac: ends its shell and removes it.
    func remoteCloseTab(_ tab: UUID)
    func remoteSelectTab(_ tab: UUID)
    func remoteSetKeepAwake(_ value: String)
    func remoteSetRemoteReady(_ on: Bool)
    func remoteUserIdleSeconds() -> Double
    /// Remote control of a tab began or ended (for the banner in the Mac panel).
    func remoteControllerChanged(_ tab: UUID, deviceName: String?)
    func remoteClientsChanged()
}

/// Captures and encodes the screen and injects remote input. Notchy's is `ScreenShare`.
/// Called on the main queue; it reports back through `RemoteServer.screenStarted`,
/// `screenFrame` and `screenStopped`, also on the main queue.
protocol RemoteScreenSource: AnyObject {
    func startScreen(maxWidth: Int, fps: Int, bitrate: Int)
    func stopScreen()
    func requestKeyframe()
    /// Nil when the input was posted, else an error to send back.
    func injectScreenInput(_ input: RemoteScreenInput) -> (code: String, message: String)?
    var screenLocked: Bool { get }
    var canControlScreen: Bool { get }
    /// The devices watching changed (for the indicator on the Mac).
    func screenViewersChanged(_ names: [String])
    /// Whether any client is watching the screen or using Unlock Mac, so the Mac needs a
    /// display to show (a virtual one when the lid is closed). Called before `startScreen`.
    func setDisplayWanted(_ wanted: Bool)
    /// Running apps and their windows, most recently used first.
    func listWindows() -> [RemoteApp]
    /// Brings a window (from the last list) or an app to the front.
    func focus(windowId: String?, pid: Int32?) -> (code: String, message: String)?
    /// missionControl, showDesktop or appWindows.
    func performScreenAction(_ action: String) -> (code: String, message: String)?
}

struct RemoteServerConfig {
    /// `RemoteWeb.bundle` in the app's resources.
    var webRoot: URL
    /// Where `scripts/build-mobile.sh` puts NotchyMobile.ipa and NotchyMobile.json.
    var mobileDirectory: URL
    /// Off only in the test harness: accept requests that didn't come through tailscale serve.
    var requireTailscale = true
    /// The Tailscale login that owns this Mac.
    var ownerLogin: () -> String? = { nil }
    /// `<name>.<tailnet>.ts.net:<port>` (or without the port for 443), when known.
    var publicHost: () -> String? = { nil }
    var macName: () -> String = { Host.current().localizedName ?? "Mac" }
    /// This Mac's identity key, which clients pin at pairing.
    var identity: RemoteServerIdentity?
}

/// One WebSocket client.
final class RemoteClient {
    enum Phase { case awaitingHello, awaitingAuth(nonce: String), ready }

    let id = UUID()
    let socket: WebSocketConnection
    /// The host the client connected to, as it will appear in its signature.
    let host: String
    let connectedAt = Date()
    var phase: Phase = .awaitingHello
    var device: RemoteDevice?
    var platform: String?
    var clientNonce: String?
    var lastReceived = Date()
    /// Tabs it receives, with the grid it last asked for.
    var attached: [UUID: (cols: Int, rows: Int)] = [:]
    /// Tabs whose output was dropped because the client fell behind; resynced on drain.
    var overflowed: Set<UUID> = []
    /// Receives the screen stream.
    var watchingScreen = false
    /// Using Screen Sharing (Unlock Mac), which also needs a display to show.
    var wantsDisplay = false
    /// Frames are skipped until the next keyframe (just started, or it fell behind).
    var screenNeedsKeyframe = true
    var lastScreenState: RemoteScreenState?

    init(socket: WebSocketConnection, host: String) {
        self.socket = socket
        self.host = host
    }

    var isReady: Bool {
        if case .ready = phase { return true }
        return false
    }
}

/// The remote access server: HTTP routes, pairing, the WebSocket protocol and who
/// controls each tab's size. See docs/remote-protocol.md.
@Observable
final class RemoteServer {
    @ObservationIgnored weak var host: RemoteHost?
    @ObservationIgnored weak var screenSource: RemoteScreenSource?
    /// Devices watching the screen right now.
    private(set) var screenViewers: [String] = []
    @ObservationIgnored let config: RemoteServerConfig
    let devices: RemoteDeviceStore
    let pairing = PairingCodes()

    /// Connected and authenticated clients, for the settings window and the notch.
    private(set) var readyClients: [RemoteClient] = []

    @ObservationIgnored private let http = HTTPServer()
    @ObservationIgnored private var clients: [UUID: RemoteClient] = [:]
    /// Tab → id of the client controlling its size. Absent: the Mac.
    @ObservationIgnored private var controllers: [UUID: UUID] = [:]
    @ObservationIgnored private var attachedCount: [UUID: Int] = [:]
    @ObservationIgnored private var handBackWork: [UUID: DispatchWorkItem] = [:]
    @ObservationIgnored private var snapshotWork: [UUID: DispatchWorkItem] = [:]
    @ObservationIgnored private var lastStateSent: [UUID: Data] = [:]
    @ObservationIgnored private var timer: DispatchSourceTimer?
    @ObservationIgnored private var installTokens: [String: (expires: Date, deviceId: String)] = [:]
    @ObservationIgnored private var screenInfo: RemoteScreenInfo?
    @ObservationIgnored private var screenParameterSets: Data?
    @ObservationIgnored private var lastKeyframeRequest = Date.distantPast

    static let handBackDelay: TimeInterval = 10
    static let autoControlIdleSeconds: Double = 120
    static let maxPendingBytes = 2 * 1024 * 1024
    static let maxClients = 32
    /// A screen viewer with more than this queued misses frames until it catches up.
    static let screenMaxPendingBytes = 768 * 1024
    /// Message size limit until a client has authenticated.
    static let preAuthMaxMessageBytes = 16 * 1024

    init(config: RemoteServerConfig, devices: RemoteDeviceStore) {
        self.config = config
        self.devices = devices
        http.handler = { [weak self] request in
            self?.route(request) ?? .response(.text(503, "Unavailable"))
        }
    }

    // MARK: - Lifecycle

    func start(port: UInt16, onReady: @escaping (UInt16) -> Void, onFailure: @escaping (Error) -> Void) throws {
        http.onReady = onReady
        http.onFailure = onFailure
        try http.start(port: port)
        timer?.cancel()
        // A dispatch timer, not a RunLoop one: it also fires while menus are tracking.
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.75, repeating: 0.75)
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.resume()
        self.timer = timer
    }

    func stop() {
        timer?.cancel()
        timer = nil
        for client in clients.values { client.socket.close(code: 1001, reason: "Remote access turned off") }
        clients.removeAll()
        endScreenIfUnwatched()
        for tab in Array(controllers.keys) { releaseToMac(tab, notify: false) }
        controllers.removeAll()
        attachedCount.removeAll()
        updateReadyClients()
        http.stop()
    }

    /// Disconnects a device (after revoking it).
    func disconnect(deviceId: String) {
        for client in clients.values where client.device?.id == deviceId {
            client.socket.send(json: errorMessage("unknown_device", "This device's pairing was removed on the Mac."))
            client.socket.close(code: 4001, reason: "Revoked")
        }
    }

    // MARK: - Calls from the app

    /// Cheap check for the terminal output hot path.
    func hasSubscribers(_ tab: UUID) -> Bool {
        (attachedCount[tab] ?? 0) > 0
    }

    func terminalOutput(_ tab: UUID, bytes: Data) {
        guard hasSubscribers(tab), snapshotWork[tab] == nil else { return }
        let frame = RemoteProtocol.binaryFrame(tab: tab, payload: bytes)
        for client in clients.values where client.isReady && client.attached[tab] != nil && !client.overflowed.contains(tab) {
            if client.socket.pendingBytes > Self.maxPendingBytes {
                client.overflowed.insert(tab)
                continue
            }
            client.socket.send(binary: frame)
        }
    }

    /// The Mac user typed or clicked in this tab: the Mac takes its size back.
    func localInput(_ tab: UUID) {
        guard controllers[tab] != nil else { return }
        releaseToMac(tab, notify: true)
    }

    /// The tab's terminal changed size (panel resized, or a grid was applied).
    func terminalResized(_ tab: UUID) {
        guard hasSubscribers(tab) else { return }
        scheduleSnapshots(tab)
    }

    func terminalExited(_ tab: UUID) {
        var message = ServerMessage(type: "terminal.exited")
        message.tab = tab
        for client in clients.values where client.isReady && client.attached[tab] != nil {
            client.socket.send(json: message)
        }
    }

    func controllerDeviceName(_ tab: UUID) -> String? {
        guard let id = controllers[tab] else { return nil }
        return clients[id]?.device?.name
    }

    func stateChanged() {
        DispatchQueue.main.async { [weak self] in self?.broadcastState() }
    }

    // MARK: - HTTP routing

    private func route(_ request: HTTPRequest) -> HTTPRouteResult {
        if request.path == "/healthz" { return .response(.text(200, "ok")) }
        if let rejection = checkTailnet(request) { return .response(rejection) }
        let publicHost = self.publicHost(for: request)

        switch (request.method, request.path) {
        case ("GET", "/"), ("GET", "/pair"), ("GET", "/index.html"):
            return .response(staticFile("index.html", host: publicHost))
        case ("GET", let path) where path.hasPrefix("/static/"):
            return .response(staticFile(String(path.dropFirst("/static/".count)), host: publicHost))
        case ("POST", "/v1/pair"):
            return .response(pair(request))
        case ("GET", "/v1/ws"):
            if let origin = request.header("origin"), !originAllowed(origin, host: publicHost) {
                RemoteAudit.log("websocket refused: origin \(origin)")
                return .response(.text(403, "Origin not allowed"))
            }
            guard clients.count < Self.maxClients else {
                return .response(.text(503, "Too many connections"))
            }
            return .upgrade { [weak self] socket in
                self?.accept(socket, host: publicHost)
            }
        case ("GET", let path) where path.hasPrefix("/install/"):
            return .response(install(path: path, host: publicHost))
        case (_, "/v1/ws"), (_, "/v1/pair"):
            return .response(.text(405, "Method not allowed"))
        default:
            return .response(.text(404, "Not found"))
        }
    }

    private func checkTailnet(_ request: HTTPRequest) -> HTTPResponse? {
        guard config.requireTailscale else { return nil }
        if request.hasHeader("tailscale-funnel-request") {
            RemoteAudit.log("refused funnel request")
            return .text(403, "Notchy doesn't accept requests from the public internet.")
        }
        guard let login = request.header("tailscale-user-login"), !login.isEmpty else {
            return .text(403, "Open this through your tailnet address.")
        }
        guard let owner = config.ownerLogin() else {
            return .text(503, "Notchy can't read this Mac's Tailscale status right now.")
        }
        guard login.caseInsensitiveCompare(owner) == .orderedSame else {
            RemoteAudit.log("refused other tailnet user", login: login)
            return .text(403, "This Mac only accepts its owner's Tailscale account.")
        }
        // tailscale serve passes the Host the client used (and refuses other host names).
        guard let expected = config.publicHost(), publicHost(for: request).caseInsensitiveCompare(expected) == .orderedSame else {
            return .text(421, "Misdirected request.")
        }
        return nil
    }

    /// The address the client used, as tailscale serve passes it on in Host.
    private func publicHost(for request: HTTPRequest) -> String {
        request.header("host") ?? ""
    }

    private func originAllowed(_ origin: String, host: String) -> Bool {
        if origin.caseInsensitiveCompare("https://" + host) == .orderedSame { return true }
        // 443 is implicit in an https origin.
        if host.hasSuffix(":443"), origin.caseInsensitiveCompare("https://" + host.dropLast(4)) == .orderedSame { return true }
        if !config.requireTailscale, origin.caseInsensitiveCompare("http://" + host) == .orderedSame { return true }
        return false
    }

    private func staticFile(_ relative: String, host: String) -> HTTPResponse {
        let root = config.webRoot.standardizedFileURL
        let file = root.appendingPathComponent(relative).standardizedFileURL
        guard file.path.hasPrefix(root.path + "/"),
              !relative.split(separator: "/").contains(where: { $0.hasPrefix(".") }),
              let data = try? Data(contentsOf: file) else {
            return .text(404, "Not found")
        }
        var response = HTTPResponse(status: 200, body: data)
        response.headers["Content-Type"] = Self.contentType(for: file.pathExtension)
        response.headers["Content-Security-Policy"] = "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self' wss://\(host); frame-ancestors 'none'; base-uri 'none'; form-action 'self'"
        response.headers["X-Frame-Options"] = "DENY"
        response.headers["Cache-Control"] = "no-cache"
        return response
    }

    private static func contentType(for ext: String) -> String {
        switch ext.lowercased() {
        case "html": return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json"
        case "webmanifest": return "application/manifest+json"
        case "png": return "image/png"
        case "svg": return "image/svg+xml"
        case "ico": return "image/x-icon"
        case "txt", "md": return "text/plain; charset=utf-8"
        default: return "application/octet-stream"
        }
    }

    // MARK: - Pairing

    private func pair(_ request: HTTPRequest) -> HTTPResponse {
        // A JSON content type can't be sent cross-origin without a preflight, which this
        // server never answers, so other web pages can't post here to burn the code.
        guard request.header("content-type")?.lowercased().hasPrefix("application/json") == true else {
            return .error(415, code: "bad_request", message: "Send the pairing request as JSON.")
        }
        if let origin = request.header("origin"), !originAllowed(origin, host: publicHost(for: request)) {
            RemoteAudit.log("pairing refused: origin \(origin)")
            return .error(403, code: "bad_request", message: "Origin not allowed.")
        }
        guard let body = try? JSONDecoder().decode(PairRequest.self, from: request.body) else {
            return .error(400, code: "bad_request", message: "Couldn't read the pairing request.")
        }
        let name = body.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 80,
              ["ios", "web"].contains(body.platform),
              ["full", "view"].contains(body.scope),
              RemoteCrypto.isValidPublicKey(body.publicKey) else {
            return .error(400, code: "bad_request", message: "The pairing request is incomplete.")
        }
        switch pairing.consume(body.code) {
        case .failure(let error):
            RemoteAudit.log("pairing failed (\(error.code))", login: request.header("tailscale-user-login"))
            return .error(error == .tooManyAttempts ? 429 : 403, code: error.code, message: error.message)
        case .success(let scope):
            let device = RemoteDevice(
                id: RemoteCrypto.newDeviceId(),
                name: name,
                platform: body.platform,
                publicKey: body.publicKey,
                scope: scope,
                pairedAt: Date(),
                lastSeenAt: nil,
                ownerLogin: request.header("tailscale-user-login")
            )
            devices.add(device)
            RemoteAudit.log("paired", device: device, login: device.ownerLogin)
            Log.info("Paired remote device \(device.name) (\(device.platform))", category: "remote")
            NotificationCenter.default.post(name: .NotchyRemoteDevicePaired, object: device.name)
            return .json(200, PairResponse(deviceId: device.id, macName: config.macName(), ownerLogin: device.ownerLogin,
                                           macPublicKey: config.identity?.publicKeyBase64))
        }
    }

    // MARK: - WebSocket

    private func accept(_ socket: WebSocketConnection, host: String) {
        let client = RemoteClient(socket: socket, host: host)
        socket.maxMessageBytes = Self.preAuthMaxMessageBytes
        clients[client.id] = client
        socket.onText = { [weak self, weak client] text in
            guard let self, let client else { return }
            client.lastReceived = Date()
            self.handleText(text, from: client)
        }
        socket.onBinary = { [weak self, weak client] data in
            guard let self, let client else { return }
            client.lastReceived = Date()
            self.handleBinary(data, from: client)
        }
        socket.onDrain = { [weak self, weak client] in
            guard let self, let client else { return }
            self.resync(client)
        }
        socket.onClose = { [weak self, weak client] in
            guard let self, let client else { return }
            self.clientClosed(client)
        }
    }

    private func clientClosed(_ client: RemoteClient) {
        guard clients.removeValue(forKey: client.id) != nil else { return }
        for tab in client.attached.keys { detach(tab, client: client) }
        stopWatchingScreen(client)
        updateDisplayWanted()
        if let device = client.device {
            RemoteAudit.log("disconnected after \(Int(Date().timeIntervalSince(client.connectedAt)))s", device: device)
        }
        updateReadyClients()
        lastStateSent.removeValue(forKey: client.id)
    }

    private func errorMessage(_ code: String, _ message: String) -> ServerMessage {
        var m = ServerMessage(type: "error")
        m.code = code
        m.message = message
        return m
    }

    private func handleText(_ text: String, from client: RemoteClient) {
        guard let message = try? JSONDecoder().decode(ClientMessage.self, from: Data(text.utf8)) else {
            client.socket.send(json: errorMessage("bad_request", "Couldn't read that message."))
            if !client.isReady { client.socket.close(code: 4000, reason: "Bad message") }
            return
        }
        switch client.phase {
        case .awaitingHello:
            guard message.type == "hello", let deviceId = message.deviceId else {
                client.socket.close(code: 4000, reason: "Expected hello")
                return
            }
            let version = message.protocolVersion ?? 0
            guard (RemoteProtocol.minimumVersion...RemoteProtocol.version).contains(version) else {
                client.socket.send(json: errorMessage("unsupported_version", "Update the app: this Notchy speaks protocol \(RemoteProtocol.version)."))
                client.socket.close(code: 4002, reason: "Unsupported version")
                return
            }
            if let clientNonce = message.clientNonce, !clientNonce.isEmpty, clientNonce.count <= 200 {
                client.clientNonce = clientNonce
            }
            guard let device = devices.device(id: deviceId) else {
                RemoteAudit.log("unknown device \(deviceId.prefix(8)) tried to connect")
                var error = errorMessage("unknown_device", "This device isn't paired with this Mac (any more).")
                error.serverSignature = serverProof(client, outcome: "unknown_device")
                client.socket.send(json: error)
                client.socket.close(code: 4001, reason: "Unknown device")
                return
            }
            client.device = device
            client.platform = message.platform
            let nonce = RemoteCrypto.randomNonce()
            client.phase = .awaitingAuth(nonce: nonce)
            var challenge = ServerMessage(type: "challenge")
            challenge.nonce = nonce
            challenge.serverTime = Date().timeIntervalSince1970
            challenge.serverSignature = serverProof(client, outcome: "challenge:" + nonce)
            client.socket.send(json: challenge)

        case .awaitingAuth(let nonce):
            guard message.type == "auth", let signature = message.signature, let device = client.device else {
                client.socket.close(code: 4000, reason: "Expected auth")
                return
            }
            let signed = RemoteProtocol.challengeMessage(nonce: nonce, deviceId: device.id, host: client.host)
            guard RemoteCrypto.verify(signature: signature, publicKey: device.publicKey, message: signed) else {
                RemoteAudit.log("signature check failed", device: device)
                client.socket.send(json: errorMessage("auth_failed", "The device key didn't match."))
                client.socket.close(code: 4003, reason: "Auth failed")
                return
            }
            client.phase = .ready
            client.socket.maxMessageBytes = 8 * 1024 * 1024
            devices.touch(id: device.id)
            RemoteAudit.log("connected", device: device)
            var ready = ServerMessage(type: "ready")
            ready.deviceId = device.id
            ready.deviceName = device.name
            ready.scope = device.scope
            ready.protocolVersion = RemoteProtocol.version
            client.socket.send(json: ready)
            updateReadyClients()
            sendState(to: client, force: true)

        case .ready:
            handleReady(message, from: client)
        }
    }

    private func serverProof(_ client: RemoteClient, outcome: String) -> String? {
        guard let clientNonce = client.clientNonce, let identity = config.identity else { return nil }
        return identity.sign(RemoteProtocol.serverProofMessage(clientNonce: clientNonce, host: client.host, outcome: outcome))
    }

    private func requireFull(_ client: RemoteClient) -> Bool {
        guard client.device?.canControl == true else {
            client.socket.send(json: errorMessage("forbidden", "This device can only view."))
            return false
        }
        return true
    }

    private func handleReady(_ message: ClientMessage, from client: RemoteClient) {
        switch message.type {
        case "ping":
            client.socket.send(json: ServerMessage(type: "pong"))
        case "terminal.attach":
            guard let tab = message.tab else { return badRequest(client) }
            attach(tab, client: client, cols: message.cols, rows: message.rows, mode: message.mode ?? "auto")
        case "terminal.detach":
            guard let tab = message.tab else { return badRequest(client) }
            detach(tab, client: client)
        case "terminal.resize", "terminal.takeControl":
            guard let tab = message.tab, let cols = message.cols, let rows = message.rows else { return badRequest(client) }
            guard requireFull(client), client.attached[tab] != nil else { return }
            client.attached[tab] = Self.clampGrid(cols, rows)
            if message.type == "terminal.takeControl" || controllers[tab] == client.id {
                takeControl(tab, client: client)
            }
        case "terminal.image":
            guard let tab = message.tab, let text = message.image else { return badRequest(client) }
            guard requireFull(client), client.attached[tab] != nil else { return }
            guard let data = Data(base64Encoded: text), let fileExtension = RemoteImages.fileExtension(of: data) else {
                client.socket.send(json: errorMessage("image_invalid", "That isn't a JPEG or PNG image."))
                return
            }
            if let failure = host?.remoteAttachImage(tab, data: data, fileExtension: fileExtension) {
                client.socket.send(json: errorMessage("image_failed", failure))
                return
            }
            let name = host?.remoteTabs().first(where: { $0.id == tab })?.name ?? tab.uuidString
            RemoteAudit.log("attached an image (\(data.count / 1024) KB) in tab \(name)", device: client.device)
            var reply = ServerMessage(type: "image.attached")
            reply.tab = tab
            client.socket.send(json: reply)
        case "terminal.releaseControl":
            guard let tab = message.tab else { return badRequest(client) }
            if controllers[tab] == client.id { releaseToMac(tab, notify: true) }
        case "tab.start":
            guard let tab = message.tab, requireFull(client) else { return }
            if host?.remoteEnsureStarted(tab) != true { noSuchTab(client) }
            stateChanged()
        case "tab.create":
            guard requireFull(client) else { return }
            host?.remoteCreateTab(groupId: message.groupId)
            stateChanged()
        case "tab.close":
            guard let tab = message.tab, requireFull(client) else { return }
            guard let name = host?.remoteTabs().first(where: { $0.id == tab })?.name else { return noSuchTab(client) }
            forgetTab(tab)
            host?.remoteCloseTab(tab)
            RemoteAudit.log("closed tab \(name)", device: client.device)
            stateChanged()
        case "tab.select":
            guard let tab = message.tab, requireFull(client) else { return }
            host?.remoteSelectTab(tab)
            stateChanged()
        case "keepAwake.set":
            guard let value = message.keepAwake, requireFull(client) else { return }
            host?.remoteSetKeepAwake(value)
            stateChanged()
        case "remoteReady.set":
            guard let on = message.on, requireFull(client) else { return }
            host?.remoteSetRemoteReady(on)
            stateChanged()
        case "screen.start":
            guard requireFull(client) else { return }
            startWatchingScreen(client, message: message)
        case "screen.stop":
            stopWatchingScreen(client)
        case "display.prepare":
            guard requireFull(client) else { return }
            client.wantsDisplay = true
            updateDisplayWanted()
        case "display.release":
            client.wantsDisplay = false
            updateDisplayWanted()
        case "screen.keyframe":
            guard client.watchingScreen else { return }
            client.screenNeedsKeyframe = true
            requestScreenKeyframe(force: true)
        case "screen.input":
            guard requireFull(client), client.watchingScreen, let input = message.input else { return }
            if let failure = screenSource?.injectScreenInput(input) {
                client.socket.send(json: errorMessage(failure.code, failure.message))
            }
        case "windows.list":
            guard requireFull(client), client.watchingScreen, let source = screenSource else { return }
            var reply = ServerMessage(type: "windows")
            reply.apps = source.listWindows()
            client.socket.send(json: reply)
        case "windows.focus":
            guard requireFull(client), client.watchingScreen, message.windowId != nil || message.pid != nil else { return }
            if let failure = screenSource?.focus(windowId: message.windowId, pid: message.pid) {
                client.socket.send(json: errorMessage(failure.code, failure.message))
            }
        case "screen.action":
            guard requireFull(client), client.watchingScreen, let action = message.action else { return }
            if let failure = screenSource?.performScreenAction(action) {
                client.socket.send(json: errorMessage(failure.code, failure.message))
            }
        case "install.request":
            guard requireFull(client) else { return }
            sendInstallLink(to: client)
        default:
            client.socket.send(json: errorMessage("bad_request", "Unknown message type \(message.type)."))
        }
    }

    private func badRequest(_ client: RemoteClient) {
        client.socket.send(json: errorMessage("bad_request", "Missing fields."))
    }

    private func noSuchTab(_ client: RemoteClient) {
        client.socket.send(json: errorMessage("no_such_tab", "That tab is gone."))
    }

    private func handleBinary(_ data: Data, from client: RemoteClient) {
        guard client.isReady, let (tab, payload) = RemoteProtocol.parseBinaryFrame(data), !payload.isEmpty else { return }
        // The client's emulator answering queries; the Mac's own emulator already answered them.
        if RemoteProtocol.isTerminalReport(payload) { return }
        guard requireFull(client) else { return }
        guard client.attached[tab] != nil else { return }
        if controllers[tab] != client.id {
            takeControl(tab, client: client)
        }
        host?.remoteInput(tab, data: payload)
    }

    // MARK: - Screen sharing

    private func startWatchingScreen(_ client: RemoteClient, message: ClientMessage) {
        guard let source = screenSource else {
            client.socket.send(json: errorMessage("screen_unavailable", "This Mac can't share its screen."))
            return
        }
        if !client.watchingScreen {
            client.watchingScreen = true
            RemoteAudit.log("screen sharing started", device: client.device)
            screenViewersUpdated()
        }
        updateDisplayWanted()
        client.screenNeedsKeyframe = true
        client.lastScreenState = nil
        source.startScreen(
            maxWidth: min(max(message.maxWidth ?? 1920, 480), 3840),
            fps: min(max(message.fps ?? 30, 5), 60),
            bitrate: min(max(message.bitrate ?? 6000, 300), 40000)
        )
        // A stream already running: send what a new viewer needs, then a fresh keyframe.
        if let info = screenInfo, let sets = screenParameterSets {
            sendScreenStarted(to: client, info: info, parameterSets: sets)
        }
        requestScreenKeyframe(force: true)
        sendScreenState(to: client)
    }

    private func stopWatchingScreen(_ client: RemoteClient) {
        guard client.watchingScreen else { return }
        client.watchingScreen = false
        RemoteAudit.log("screen sharing stopped", device: client.device)
        screenViewersUpdated()
        endScreenIfUnwatched()
    }

    private var screenWatchers: [RemoteClient] {
        clients.values.filter { $0.isReady && $0.watchingScreen }
    }

    private func endScreenIfUnwatched() {
        guard screenWatchers.isEmpty else { return }
        screenSource?.stopScreen()
        screenInfo = nil
        screenParameterSets = nil
    }

    private func updateDisplayWanted() {
        screenSource?.setDisplayWanted(clients.values.contains { $0.isReady && ($0.watchingScreen || $0.wantsDisplay) })
    }

    private func screenViewersUpdated() {
        screenViewers = screenWatchers.sorted { $0.connectedAt < $1.connectedAt }.compactMap { $0.device?.name }
        screenSource?.screenViewersChanged(screenViewers)
        updateDisplayWanted()
        for client in screenWatchers { sendScreenState(to: client) }
    }

    private func requestScreenKeyframe(force: Bool) {
        let now = Date()
        guard force || now.timeIntervalSince(lastKeyframeRequest) > 1 else { return }
        lastKeyframeRequest = now
        screenSource?.requestKeyframe()
    }

    private func sendScreenStarted(to client: RemoteClient, info: RemoteScreenInfo, parameterSets: Data) {
        var started = ServerMessage(type: "screen.started")
        started.screen = info
        client.socket.send(json: started)
        client.socket.send(binary: RemoteProtocol.screenFrame(kind: .parameterSets, flags: 0, time: 0, data: parameterSets))
        client.screenNeedsKeyframe = true
    }

    private func sendScreenState(to client: RemoteClient) {
        guard client.watchingScreen, let source = screenSource else { return }
        let state = RemoteScreenState(locked: source.screenLocked, canControl: source.canControlScreen, viewers: screenViewers)
        guard state != client.lastScreenState else { return }
        client.lastScreenState = state
        var message = ServerMessage(type: "screen.state")
        message.screenState = state
        client.socket.send(json: message)
    }

    /// The stream (re)started, or its encoding changed: every viewer needs the new format.
    func screenStarted(_ info: RemoteScreenInfo, parameterSets: [Data]) {
        let packed = RemoteProtocol.packParameterSets(parameterSets)
        screenInfo = info
        screenParameterSets = packed
        for client in screenWatchers { sendScreenStarted(to: client, info: info, parameterSets: packed) }
    }

    /// One encoded frame (AVCC). Viewers that are behind, or waiting for a keyframe, skip it.
    func screenFrame(_ data: Data, keyframe: Bool, time: UInt64) {
        let watchers = screenWatchers
        guard !watchers.isEmpty else { return }
        let frame = RemoteProtocol.screenFrame(kind: .frame, flags: keyframe ? RemoteProtocol.screenKeyframeFlag : 0, time: time, data: data)
        var wantKeyframe = false
        for client in watchers {
            if client.screenNeedsKeyframe && !keyframe {
                wantKeyframe = true
                continue
            }
            if client.socket.pendingBytes > Self.screenMaxPendingBytes {
                client.screenNeedsKeyframe = true
                wantKeyframe = true
                continue
            }
            client.socket.send(binary: frame)
            if keyframe { client.screenNeedsKeyframe = false }
        }
        if wantKeyframe { requestScreenKeyframe(force: false) }
    }

    /// The stream ended on the Mac's side (permission missing, stopped at the Mac, an error).
    func screenStopped(code: String, message: String) {
        var stopped = ServerMessage(type: "screen.stopped")
        stopped.code = code
        stopped.message = message
        for client in screenWatchers {
            client.socket.send(json: stopped)
            client.watchingScreen = false
            RemoteAudit.log("screen sharing ended (\(code))", device: client.device)
        }
        screenInfo = nil
        screenParameterSets = nil
        screenViewersUpdated()
    }

    /// Stops every viewer (the Stop button on the Mac).
    func stopScreenSharing() {
        screenStopped(code: "mac_stopped", message: "Screen sharing was stopped on the Mac.")
        screenSource?.stopScreen()
    }

    // MARK: - Terminals and control

    private static func clampGrid(_ cols: Int, _ rows: Int) -> (cols: Int, rows: Int) {
        (min(max(cols, 20), 400), min(max(rows, 5), 200))
    }

    private func attach(_ tab: UUID, client: RemoteClient, cols: Int?, rows: Int?, mode: String) {
        guard let host else { return noSuchTab(client) }
        if client.device?.canControl != true {
            // Starting a tab can resume a conversation with its permissions: full scope only.
            guard host.remoteTabs().first(where: { $0.id == tab })?.hasStarted == true else {
                client.socket.send(json: errorMessage("forbidden", "This device can only view tabs that are already running."))
                return
            }
        }
        guard host.remoteEnsureStarted(tab) else { return noSuchTab(client) }
        let grid = Self.clampGrid(cols ?? 80, rows ?? 24)
        if client.attached[tab] == nil {
            attachedCount[tab, default: 0] += 1
        }
        client.attached[tab] = grid
        client.overflowed.remove(tab)
        handBackWork.removeValue(forKey: tab)?.cancel()

        let wantsControl: Bool
        switch mode {
        case "control": wantsControl = true
        case "view": wantsControl = false
        default:
            // Someone at the Mac recently: don't pull the terminal out from under them.
            wantsControl = controllers[tab] == client.id || host.remoteUserIdleSeconds() >= Self.autoControlIdleSeconds
        }
        if wantsControl, client.device?.canControl == true {
            takeControl(tab, client: client)
        } else {
            sendSnapshot(tab, to: client)
        }
        stateChanged()
    }

    /// A tab is being closed: tell the clients watching it and drop everything kept for it.
    private func forgetTab(_ tab: UUID) {
        var exited = ServerMessage(type: "terminal.exited")
        exited.tab = tab
        for client in clients.values where client.attached.removeValue(forKey: tab) != nil {
            client.overflowed.remove(tab)
            client.socket.send(json: exited)
        }
        attachedCount.removeValue(forKey: tab)
        controllers.removeValue(forKey: tab)
        handBackWork.removeValue(forKey: tab)?.cancel()
        snapshotWork.removeValue(forKey: tab)?.cancel()
    }

    private func detach(_ tab: UUID, client: RemoteClient) {
        guard client.attached.removeValue(forKey: tab) != nil else { return }
        client.overflowed.remove(tab)
        attachedCount[tab, default: 1] -= 1
        if attachedCount[tab] ?? 0 <= 0 { attachedCount.removeValue(forKey: tab) }
        guard controllers[tab] == client.id else { return }
        // Give it back a little later, so switching apps or a dropped connection
        // that comes straight back doesn't bounce the Mac panel's size.
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.handBackWork.removeValue(forKey: tab)
            if let id = self.controllers[tab], self.clients[id]?.attached[tab] == nil {
                self.releaseToMac(tab, notify: true)
            }
        }
        handBackWork[tab]?.cancel()
        handBackWork[tab] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.handBackDelay, execute: work)
    }

    private func takeControl(_ tab: UUID, client: RemoteClient) {
        guard let grid = client.attached[tab] else { return }
        handBackWork.removeValue(forKey: tab)?.cancel()
        let changed = controllers[tab] != client.id
        controllers[tab] = client.id
        host?.remoteApplyGrid(tab, cols: grid.cols, rows: grid.rows)
        if changed {
            host?.remoteControllerChanged(tab, deviceName: client.device?.name)
            stateChanged()
        }
        scheduleSnapshots(tab)
    }

    private func releaseToMac(_ tab: UUID, notify: Bool) {
        handBackWork.removeValue(forKey: tab)?.cancel()
        guard controllers.removeValue(forKey: tab) != nil else { return }
        host?.remoteApplyGrid(tab, cols: nil, rows: nil)
        host?.remoteControllerChanged(tab, deviceName: nil)
        if notify {
            scheduleSnapshots(tab)
            stateChanged()
        }
    }

    /// Fresh snapshots for everyone on this tab, once the size has settled. Output is
    /// held back meanwhile: it would be drawn at the old size and then reset anyway.
    private func scheduleSnapshots(_ tab: UUID) {
        snapshotWork[tab]?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.snapshotWork.removeValue(forKey: tab)
            for client in self.clients.values where client.isReady && client.attached[tab] != nil {
                self.sendSnapshot(tab, to: client)
            }
        }
        snapshotWork[tab] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    private func sendSnapshot(_ tab: UUID, to client: RemoteClient) {
        guard let snapshot = host?.remoteSnapshot(tab) else { return }
        client.overflowed.remove(tab)
        var message = ServerMessage(type: "terminal.snapshot")
        message.tab = tab
        message.cols = snapshot.cols
        message.rows = snapshot.rows
        message.data = snapshot.data
        message.mode = controllers[tab] == client.id ? "control" : "view"
        message.controller = controllerDescription(tab)
        message.controllerName = controllerDeviceName(tab)
        client.socket.send(json: message)
    }

    private func controllerDescription(_ tab: UUID) -> String {
        guard let id = controllers[tab], let deviceId = clients[id]?.device?.id else { return "mac" }
        return deviceId
    }

    private func resync(_ client: RemoteClient) {
        let tabs = client.overflowed
        for tab in tabs where client.attached[tab] != nil {
            sendSnapshot(tab, to: client)
        }
    }

    // MARK: - State

    private func tick() {
        let now = Date()
        for client in Array(clients.values) {
            // Authenticated: 60 s of silence. Not yet: 15 s from connecting, whatever it sends.
            let expired = client.isReady
                ? now.timeIntervalSince(client.lastReceived) > 60
                : now.timeIntervalSince(client.connectedAt) > 15
            if expired {
                client.socket.close(code: 4008, reason: "Timed out")
                clientClosed(client)
            }
        }
        installTokens = installTokens.filter { $0.value.expires > now }
        for client in screenWatchers { sendScreenState(to: client) }
        broadcastState()
    }

    private func broadcastState() {
        for client in clients.values where client.isReady {
            sendState(to: client, force: false)
        }
    }

    private func sendState(to client: RemoteClient, force: Bool) {
        guard let host else { return }
        var message = ServerMessage(type: "state")
        var tabs = host.remoteTabs()
        for i in tabs.indices {
            tabs[i].controller = controllerDescription(tabs[i].id)
            tabs[i].controllerName = controllerDeviceName(tabs[i].id)
        }
        message.tabs = tabs
        message.groups = host.remoteGroups()
        var mac = host.remoteMacState()
        mac.otherClients = readyClients.filter { $0.id != client.id }.compactMap { $0.device?.name }
        message.mac = mac
        guard let data = try? JSONEncoder().encode(message) else { return }
        if !force, lastStateSent[client.id] == data { return }
        lastStateSent[client.id] = data
        if let text = String(data: data, encoding: .utf8) { client.socket.send(text: text) }
    }

    private func updateReadyClients() {
        readyClients = clients.values.filter(\.isReady).sorted { $0.connectedAt < $1.connectedAt }
        host?.remoteClientsChanged()
        stateChanged()
    }

    // MARK: - iOS install

    var mobileIPA: URL { config.mobileDirectory.appendingPathComponent("NotchyMobile.ipa") }
    var mobileInfoURL: URL { config.mobileDirectory.appendingPathComponent("NotchyMobile.json") }

    struct MobileBuildInfo: Codable {
        var version: String?
        var build: String?
        var bundleId: String?
        var expiresAt: Double?
    }

    func mobileBuildInfo() -> MobileBuildInfo? {
        guard FileManager.default.fileExists(atPath: mobileIPA.path),
              let data = try? Data(contentsOf: mobileInfoURL) else { return nil }
        return try? JSONDecoder().decode(MobileBuildInfo.self, from: data)
    }

    private func sendInstallLink(to client: RemoteClient) {
        guard mobileBuildInfo() != nil else {
            client.socket.send(json: errorMessage("no_build", "No iPhone build on this Mac yet. Run scripts/build-mobile.sh in the Notchy repo."))
            return
        }
        let token = RemoteCrypto.token()
        let expires = Date().addingTimeInterval(600)
        guard let deviceId = client.device?.id else { return }
        installTokens[token] = (expires, deviceId)
        let manifest = "https://\(client.host)/install/\(token)/manifest.plist"
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: ":/?&=")
        var message = ServerMessage(type: "install")
        message.url = "itms-services://?action=download-manifest&url=" + (manifest.addingPercentEncoding(withAllowedCharacters: allowed) ?? manifest)
        message.expiresAt = expires.timeIntervalSince1970
        client.socket.send(json: message)
        if let device = client.device { RemoteAudit.log("install link issued", device: device) }
    }

    private func install(path: String, host: String) -> HTTPResponse {
        let parts = path.split(separator: "/").map(String.init) // ["install", token, file]
        // Good for 10 minutes and only while the device that asked is still paired.
        guard parts.count == 3, let token = installTokens[parts[1]], token.expires > Date(),
              devices.device(id: token.deviceId) != nil,
              let info = mobileBuildInfo() else {
            return .text(404, "This install link expired. Ask for a new one in Notchy.")
        }
        switch parts[2] {
        case "manifest.plist":
            let ipaURL = "https://\(host)/install/\(parts[1])/NotchyMobile.ipa"
            let plist: [String: Any] = [
                "items": [[
                    "assets": [["kind": "software-package", "url": ipaURL]],
                    "metadata": [
                        "bundle-identifier": info.bundleId ?? "com.eregar.notchy.remote",
                        "bundle-version": info.version ?? "1.0",
                        "kind": "software",
                        "title": "Notchy",
                    ],
                ]],
            ]
            guard let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) else {
                return .text(500, "Couldn't build the manifest")
            }
            return HTTPResponse(status: 200, headers: ["Content-Type": "text/xml"], body: data)
        case "NotchyMobile.ipa":
            RemoteAudit.log("iOS build downloaded")
            var response = HTTPResponse(status: 200, headers: ["Content-Type": "application/octet-stream"])
            response.file = mobileIPA
            return response
        default:
            return .text(404, "Not found")
        }
    }
}

extension Notification.Name {
    static let NotchyRemoteDevicePaired = Notification.Name("NotchyRemoteDevicePaired")
}
