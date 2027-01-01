import AppKit

/// Turns remote access on and off: the loopback server, the `tailscale serve` entry,
/// pairing, and the hooks the terminals call. One instance, created at launch.
@Observable
final class RemoteAccess {
    static let shared = RemoteAccess()

    enum Phase: Equatable {
        case off
        case starting
        case running
        /// Tailscale needs something enabled in its admin console first (the URL opens it).
        case needsApproval(url: String, message: String)
        case failed(String)
    }

    private(set) var phase: Phase = .off
    /// Set when the saved local port was taken by another process at start.
    var portWarning: String?
    private(set) var isEnabled: Bool
    /// Port of the HTTPS address on the tailnet (`tailscale serve --https=<port>`).
    private(set) var httpsPort: Int
    let server: RemoteServer
    let tailscale = TailscaleBridge.shared

    @ObservationIgnored private let host = NotchyRemoteHost()
    @ObservationIgnored private let screenShare = ScreenShare()
    @ObservationIgnored private var localPort: UInt16
    @ObservationIgnored private var statusTimer: Timer?
    @ObservationIgnored private var started = false

    private static let enabledKey = "remoteAccessEnabled"
    private static let httpsPortKey = "remoteAccessHTTPSPort"
    private static let localPortKey = "remoteAccessLocalPort"

    static var supportDirectory: URL {
        #if DEBUG
        // Development only: keep a test copy's devices, socket and log away from the real ones.
        if let dir = ProcessInfo.processInfo.environment["NOTCHY_REMOTE_SUPPORT_DIR"] { return URL(fileURLWithPath: dir) }
        #endif
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Notchy")
    }

    #if DEBUG
    /// Development only: serve plain loopback without Tailscale (no identity checks, no `tailscale serve`).
    static let developmentWithoutTailscale = ProcessInfo.processInfo.environment["NOTCHY_REMOTE_DEV_NO_TAILSCALE"] == "1"
    #else
    static let developmentWithoutTailscale = false
    #endif

    private init() {
        let defaults = UserDefaults.standard
        isEnabled = defaults.bool(forKey: Self.enabledKey)
        let savedHTTPS = defaults.integer(forKey: Self.httpsPortKey)
        httpsPort = savedHTTPS > 0 ? savedHTTPS : RemoteProtocol.defaultPort
        localPort = UInt16(clamping: defaults.integer(forKey: Self.localPortKey))

        let webRoot = Bundle.main.resourceURL?.appendingPathComponent("RemoteWeb.bundle")
            ?? URL(fileURLWithPath: "/nonexistent")
        let tailscale = TailscaleBridge.shared
        var config = RemoteServerConfig(
            webRoot: webRoot,
            mobileDirectory: Self.supportDirectory.appendingPathComponent("Mobile")
        )
        config.ownerLogin = { tailscale.status?.ownerLogin }
        config.publicHost = {
            guard let dns = tailscale.status?.dnsName else { return nil }
            let saved = UserDefaults.standard.integer(forKey: Self.httpsPortKey)
            let port = saved > 0 ? saved : RemoteProtocol.defaultPort
            return port == 443 ? dns : "\(dns):\(port)"
        }
        if Self.developmentWithoutTailscale {
            config.requireTailscale = false
            RemoteAudit.fileURL = Self.supportDirectory.appendingPathComponent("remote.log")
        }
        config.identity = RemoteServerIdentity(fileURL: Self.supportDirectory.appendingPathComponent("remote-identity.key"))
        let devices = RemoteDeviceStore(fileURL: Self.supportDirectory.appendingPathComponent("remote-devices.json"))
        server = RemoteServer(config: config, devices: devices)
        host.server = server
        server.host = host
        screenShare.server = server
        server.screenSource = screenShare
    }

    /// At launch.
    func start() {
        guard !started else { return }
        started = true
        RemoteReady.shared.start()
        ControlSocket.shared.start()
        Task {
            await tailscale.refresh()
            if isEnabled { await enable() }
        }
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { await self.periodicCheck() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        statusTimer = timer
    }

    /// At quit.
    func shutdown() {
        server.stop()
        if isEnabled, !Self.developmentWithoutTailscale {
            // Turned back on at the next launch. Leaving it would forward the address to a
            // port nobody owns while Notchy isn't running.
            tailscale.disableServeNow(httpsPort: httpsPort)
        }
        RemoteReady.shared.shutdown()
        ControlSocket.shared.stop()
    }

    var publicHost: String? {
        guard let dns = tailscale.status?.dnsName else { return nil }
        return httpsPort == 443 ? dns : "\(dns):\(httpsPort)"
    }

    var publicURL: String? { publicHost.map { "https://\($0)" } }

    // MARK: - On / off

    func setEnabled(_ enabled: Bool) async {
        isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
        if enabled {
            await enable()
        } else {
            await disable()
        }
    }

    func setHTTPSPort(_ port: Int) async {
        guard (1...65535).contains(port), port != httpsPort else { return }
        let wasRunning = isEnabled
        if wasRunning, !Self.developmentWithoutTailscale { await tailscale.disableServe(httpsPort: httpsPort) }
        httpsPort = port
        UserDefaults.standard.set(port, forKey: Self.httpsPortKey)
        if wasRunning { await enable() }
    }

    private func enable() async {
        phase = .starting
        if Self.developmentWithoutTailscale {
            if let port = await startServer() {
                phase = .running
                Log.info("Remote access (development, no Tailscale) on 127.0.0.1:\(port)", category: "remote")
            }
            return
        }
        guard let status = await tailscale.refresh(), status.isRunning else {
            phase = .failed(tailscale.lastError ?? "Tailscale isn't running or isn't signed in.")
            return
        }
        guard status.ownerLogin != nil else {
            phase = .failed("This Mac belongs to a Tailscale tag, not a person, so Notchy can't tell who its owner is.")
            return
        }
        let port = await startServer()
        guard let port else { return }
        switch await tailscale.enableServe(httpsPort: httpsPort, localPort: port) {
        case .ok:
            phase = .running
            Log.info("Remote access on at \(publicURL ?? "?") -> 127.0.0.1:\(port)", category: "remote")
            RemoteAudit.log("remote access on")
        case .needsApproval(let url, let message):
            phase = .needsApproval(url: url, message: message)
        case .failed(let message):
            phase = .failed(message)
        }
        await tailscale.refresh()
    }

    private func startServer() async -> UInt16? {
        await withCheckedContinuation { (continuation: CheckedContinuation<UInt16?, Never>) in
            var resumed = false
            let finish: (UInt16?) -> Void = { value in
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: value)
            }
            do {
                try server.start(port: localPort, onReady: { [weak self] port in
                    guard let self else { return }
                    self.localPort = port
                    UserDefaults.standard.set(Int(port), forKey: Self.localPortKey)
                    finish(port)
                }, onFailure: { [weak self] error in
                    guard let self else { return }
                    Log.warning("Remote server failed on port \(self.localPort): \(error.localizedDescription)", category: "remote")
                    if self.localPort != 0 {
                        // The saved port is taken: let the system pick one and point serve at it.
                        // Something else listening where the address pointed is worth a look.
                        self.portWarning = "Port \(self.localPort) was already in use when remote access started, so it moved to a new port. If no other app should be listening there, check for other accounts on this Mac and remove browser pairings in the device list."
                        RemoteAudit.log("local port \(self.localPort) was taken by another process")
                        self.localPort = 0
                        Task {
                            let port = await self.startServer()
                            finish(port)
                        }
                    } else {
                        self.phase = .failed("Couldn't open a local port: \(error.localizedDescription)")
                        finish(nil)
                    }
                })
            } catch {
                phase = .failed("Couldn't start the server: \(error.localizedDescription)")
                finish(nil)
            }
        }
    }

    private func disable() async {
        server.stop()
        pairingCancel()
        if !Self.developmentWithoutTailscale { await tailscale.disableServe(httpsPort: httpsPort) }
        phase = .off
        RemoteAudit.log("remote access off")
        Log.info("Remote access off", category: "remote")
    }

    /// Re-checks Tailscale and the serve entry; repairs the entry if it went missing.
    func periodicCheck() async {
        await tailscale.refresh()
        guard isEnabled, !Self.developmentWithoutTailscale else { return }
        switch phase {
        case .running:
            let target = await tailscale.serveTarget(httpsPort: httpsPort)
            if target != "http://127.0.0.1:\(localPort)" {
                Log.warning("tailscale serve entry changed (\(target ?? "none")); restoring", category: "remote")
                if case .failed(let message) = await tailscale.enableServe(httpsPort: httpsPort, localPort: localPort) {
                    phase = .failed(message)
                }
            }
        case .needsApproval, .failed:
            await enable()
        default:
            break
        }
    }

    /// Cuts every connection at once and turns remote access off (status item menu).
    func killSwitch() {
        Task { await setEnabled(false) }
    }

    // MARK: - Pairing

    var pairingCode: String? { server.pairing.isActive ? server.pairing.code : nil }

    var pairingURL: String? {
        guard let code = pairingCode, let url = publicURL else { return nil }
        return "\(url)/pair#\(code)"
    }

    @discardableResult
    func createPairingCode(scope: String = "full") -> String {
        server.pairing.create(scope: scope)
    }

    func pairingCancel() {
        server.pairing.cancel()
    }

    func revoke(_ device: RemoteDevice) {
        server.devices.remove(id: device.id)
        server.disconnect(deviceId: device.id)
        RemoteAudit.log("revoked", device: device)
    }

    // MARK: - Terminal hooks (main thread)

    func terminalOutput(in tab: UUID, bytes: ArraySlice<UInt8>) {
        guard server.hasSubscribers(tab) else { return }
        server.terminalOutput(tab, bytes: Data(bytes))
    }

    func localInput(in tab: UUID) {
        server.localInput(tab)
    }

    func terminalResized(in tab: UUID) {
        server.terminalResized(tab)
    }

    func terminalExited(in tab: UUID) {
        server.terminalExited(tab)
    }
}
