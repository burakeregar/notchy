import CryptoKit
import Foundation
import Observation

/// Receives one attached tab's terminal traffic. Held weakly by the connection.
protocol TerminalSink: AnyObject {
    func handleSnapshot(_ message: ServerMessage)
    func handleOutput(_ bytes: Data)
    func handleExited()
    /// The socket is authenticated (again): attach now.
    func connectionReady()
    func connectionLost()
    /// terminal.image was saved and its path pasted into the prompt, or it failed.
    func handleImageResult(error: String?)
}

/// Receives the screen stream (see ScreenSession). Held weakly by the connection.
protocol ScreenSink: AnyObject {
    /// screen.started, screen.state or screen.stopped.
    func screenMessage(_ message: ServerMessage)
    /// A binary screen payload (parameter sets or a frame).
    func screenPayload(_ payload: Data)
    func screenError(code: String, message: String)
    func connectionReady()
    func connectionLost()
}

/// The live WebSocket to one paired Mac: handshake, state, terminal routing, keepalive
/// and reconnecting.
@Observable
final class MacConnection {
    enum Phase: Equatable {
        case idle
        case connecting
        case authenticating
        case ready
        /// Waiting to retry after a failure.
        case waiting(until: Date)
        /// Face ID was cancelled; retried after the lock overlay's Unlock.
        case locked
        /// The Mac no longer knows this device key. Needs pairing again.
        case revoked
        /// Stopped for a reason retrying won't fix.
        case failed(String)
    }

    let pairingId: UUID
    private(set) var phase: Phase = .idle
    /// Why the last attempt failed, for the status line.
    private(set) var lastError: String?
    private(set) var tabs: [RemoteTab] = []
    private(set) var groups: [RemoteGroup] = []
    private(set) var mac: RemoteMacState?
    private(set) var scope: String?
    private(set) var lastStateAt: Date?
    /// A request error from the Mac (`forbidden`, `no_such_tab`, …), shown briefly.
    var notice: String?
    /// Set when an `install` answer arrives; the UI opens it and clears it.
    var installURL: URL?

    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var retryIndex = 0
    @ObservationIgnored private var authFailures = 0
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var pingTask: Task<Void, Never>?
    @ObservationIgnored private var lastReceived = Date()
    @ObservationIgnored private var sinks: [UUID: WeakSink] = [:]
    @ObservationIgnored weak var screenSink: ScreenSink?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    /// Sent in hello; the Mac signs it with its identity key.
    @ObservationIgnored private var clientNonce = ""
    /// The Mac proved itself on this socket, so its errors can be trusted.
    @ObservationIgnored private var serverVerified = false
    @ObservationIgnored private let session: URLSession

    private static let backoff: [TimeInterval] = [1, 2, 5, 10, 30]
    private static let pingInterval: TimeInterval = 20
    /// No frame at all for this long (pings get pongs) means the socket is dead.
    private static let silenceLimit: TimeInterval = 50

    private struct WeakSink {
        weak var sink: TerminalSink?
    }

    init(pairingId: UUID) {
        self.pairingId = pairingId
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: config)
    }

    var pairing: Pairing? { PairingStore.shared.pairing(pairingId) }
    var isReady: Bool { phase == .ready }
    /// Counts authenticated connections, so per-connection requests can be sent again
    /// after a reconnect (the Mac forgets them with the old connection).
    @ObservationIgnored private(set) var readyCount = 0
    var canWrite: Bool { isReady && scope != "view" }

    // MARK: Lifecycle

    /// Connects now, dropping any socket or pending retry.
    func connect() {
        guard let pairing else { return }
        #if DEBUG
        if DebugDemo.isEnabled && pairingId == DebugDemo.pairingId {
            phase = .ready
            scope = "full"
            tabs = DebugDemo.tabs
            groups = DebugDemo.groups
            mac = DebugDemo.mac
            return
        }
        #endif
        if pairing.revoked {
            phase = .revoked
            return
        }
        closeSocket()
        generation += 1
        let gen = generation
        phase = .connecting

        var request = URLRequest(url: pairing.webSocketURL)
        request.timeoutInterval = 15
        let task = session.webSocketTask(with: request)
        // Snapshots carry up to 1,000 lines of scrollback with colors; the default is 1 MB.
        task.maximumMessageSize = 32 * 1024 * 1024
        socket = task
        lastReceived = Date()
        task.resume()

        var hello = ClientMessage(type: "hello")
        hello.deviceId = pairing.deviceId
        hello.protocolVersion = RemoteProtocol.version
        hello.appVersion = BuildInfo.version
        hello.platform = "ios"
        clientNonce = Self.randomNonce()
        serverVerified = false
        hello.clientNonce = clientNonce
        send(hello)

        Task { await receiveLoop(task: task, generation: gen) }
    }

    /// Pull to refresh, foreground, network change.
    func reconnectNow() {
        if case .revoked = phase { return }
        if case .failed = phase { authFailures = 0 }
        retryIndex = 0
        connect()
    }

    /// Connects unless already connected or connecting.
    func ensureConnected() {
        switch phase {
        case .ready, .connecting, .authenticating, .revoked: return
        case .failed: return
        case .idle, .waiting, .locked: reconnectNow()
        }
    }

    /// App went to the background: close cleanly. The Mac hands the size back 10 s later.
    func disconnect() {
        closeSocket()
        generation += 1
        if case .revoked = phase { return }
        if case .failed = phase { return }
        phase = .idle
        notifyLost()
    }

    private func closeSocket() {
        retryTask?.cancel()
        retryTask = nil
        pingTask?.cancel()
        pingTask = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
    }

    /// A quick check after a network change: a socket on a vanished interface can look
    /// alive for a while. No answer within 5 s means reconnect.
    func probe() {
        guard isReady else {
            ensureConnected()
            return
        }
        let sentAt = Date()
        let gen = generation
        send(ClientMessage(type: "ping"))
        Task {
            try? await Task.sleep(for: .seconds(5))
            guard gen == generation, isReady, lastReceived < sentAt else { return }
            failed("No answer after the network changed")
        }
    }

    // MARK: Receiving

    private func receiveLoop(task: URLSessionWebSocketTask, generation gen: Int) async {
        while gen == generation {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await task.receive()
            } catch {
                guard gen == generation else { return }
                failed(Self.describe(error, closeCode: task.closeCode, reason: task.closeReason))
                return
            }
            guard gen == generation else { return }
            lastReceived = Date()
            switch message {
            case .string(let text):
                handleText(Data(text.utf8))
            case .data(let data):
                handleBinary(data)
            @unknown default:
                break
            }
        }
    }

    private func handleBinary(_ data: Data) {
        guard let frame = RemoteProtocol.parseBinaryFrame(data) else { return }
        if frame.tab == RemoteProtocol.screenStreamId {
            screenSink?.screenPayload(frame.payload)
            return
        }
        sinks[frame.tab]?.sink?.handleOutput(frame.payload)
    }

    private func handleText(_ data: Data) {
        guard let message = try? JSONDecoder().decode(ServerMessage.self, from: data) else { return }
        switch message.type {
        case "challenge":
            guard let nonce = message.nonce else { return }
            guard verifyServer(message.serverSignature, outcome: "challenge:" + nonce) else {
                // Not the Mac we paired with (or an old Notchy without an identity key).
                // Sign nothing and try again later: the real one may be back by then.
                failed("Something answered at this address, but it couldn't prove it's the Mac you paired with.")
                return
            }
            serverVerified = true
            authenticate(nonce: nonce)
        case "ready":
            readyCount += 1
            phase = .ready
            lastError = nil
            retryIndex = 0
            authFailures = 0
            scope = message.scope
            startPinging()
            for entry in sinks.values { entry.sink?.connectionReady() }
            screenSink?.connectionReady()
        case "state":
            if let tabs = message.tabs { self.tabs = tabs }
            if let groups = message.groups { self.groups = groups }
            if let mac = message.mac {
                self.mac = mac
                if mac.name != pairing?.macName, !mac.name.isEmpty {
                    PairingStore.shared.update(pairingId) { $0.macName = mac.name }
                }
            }
            lastStateAt = Date()
        case "terminal.snapshot":
            if let tab = message.tab { sinks[tab]?.sink?.handleSnapshot(message) }
        case "terminal.exited":
            if let tab = message.tab { sinks[tab]?.sink?.handleExited() }
        case "screen.started", "screen.state", "screen.stopped", "windows":
            screenSink?.screenMessage(message)
        case "image.attached":
            if let tab = message.tab { sinks[tab]?.sink?.handleImageResult(error: nil) }
        case "install":
            if let text = message.url, let url = URL(string: text) { installURL = url }
        case "error":
            handleError(code: message.code ?? "", message: message.message ?? "", signature: message.serverSignature)
        case "pong":
            break
        default:
            break
        }
    }

    private static func randomNonce() -> String {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<32).map { _ in UInt8.random(in: 0...255, using: &generator) }).base64EncodedString()
    }

    /// Checks the Mac's signature over this connection's nonce. Pairings made before the
    /// Mac had an identity key have nothing to check against and are accepted.
    private func verifyServer(_ signature: String?, outcome: String) -> Bool {
        guard let pairing, let keyText = pairing.macPublicKey else { return true }
        guard let signature, let signatureData = Data(base64Encoded: signature),
              let keyData = Data(base64Encoded: keyText),
              let key = try? P256.Signing.PublicKey(x963Representation: keyData),
              let ecdsa = try? P256.Signing.ECDSASignature(rawRepresentation: signatureData) else { return false }
        let message = RemoteProtocol.serverProofMessage(clientNonce: clientNonce, host: pairing.hostHeader, outcome: outcome)
        return key.isValidSignature(ecdsa, for: message)
    }

    private func handleError(code: String, message: String, signature: String?) {
        if code.hasPrefix("image_") {
            // Errors carry no tab; only the tab sending an image takes it.
            let text = message.isEmpty ? "The Mac couldn't add the image." : message
            for entry in sinks.values { entry.sink?.handleImageResult(error: text) }
            return
        }
        if code.hasPrefix("screen_"), let screenSink {
            screenSink.screenError(code: code, message: message)
            return
        }
        // A Notchy from before screen sharing doesn't know the screen.* messages.
        if code == "bad_request", message.contains("screen."), let screenSink {
            screenSink.screenError(code: "screen_unsupported", message: "Update Notchy on the Mac to share its screen.")
            return
        }
        switch code {
        case "unknown_device":
            // Before the handshake finishes, only believe it when the Mac signed it, so an
            // impostor can't make the app drop its pairing.
            if !serverVerified, !verifyServer(signature, outcome: "unknown_device") {
                failed("Something answered at this address, but it couldn't prove it's the Mac you paired with.")
                return
            }
            closeSocket()
            generation += 1
            PairingStore.shared.update(pairingId) { $0.revoked = true }
            phase = .revoked
            lastError = message.isEmpty ? "This iPhone's pairing was removed on the Mac." : message
            notifyLost()
        case "unsupported_version":
            closeSocket()
            generation += 1
            phase = .failed(message.isEmpty ? "This app is too old or too new for Notchy on the Mac. Update one of them." : message)
            notifyLost()
        case "auth_failed":
            authFailures += 1
            lastError = message.isEmpty ? "The Mac didn't accept this iPhone's signature." : message
            if authFailures >= 3 {
                closeSocket()
                generation += 1
                phase = .failed((lastError ?? "") + " Try pairing again.")
                notifyLost()
            }
            // Otherwise the server closes the socket and the receive loop schedules a retry.
        default:
            let text: String
            switch code {
            case "forbidden": text = "This iPhone is paired as view-only."
            case "no_such_tab": text = "That tab no longer exists on the Mac."
            case "no_build": text = "The Mac has no app build to install. Run scripts/build-mobile.sh on the Mac."
            default: text = message.isEmpty ? "The Mac reported an error (\(code))." : message
            }
            showNotice(text)
        }
    }

    func showNotice(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            notice = nil
        }
    }

    private func authenticate(nonce: String) {
        guard let pairing else { return }
        phase = .authenticating
        let gen = generation
        Task {
            do {
                let context = pairing.keyKind == .secureEnclave
                    ? try await BiometricGate.shared.authenticatedContext()
                    : nil
                guard gen == generation else { return }
                let message = RemoteProtocol.challengeMessage(nonce: nonce, deviceId: pairing.deviceId, host: pairing.hostHeader)
                let reference = pairing.keyReference
                let kind = pairing.keyKind
                // LAContext isn't Sendable, but it's only read by the one signature below.
                nonisolated(unsafe) let unsafeContext = context
                let signature = try await Task.detached(priority: .userInitiated) {
                    try DeviceKey.sign(message, reference: reference, kind: kind, context: unsafeContext)
                }.value
                var auth = ClientMessage(type: "auth")
                auth.signature = signature.base64EncodedString()
                send(auth)
            } catch is BiometricGate.GateError {
                guard gen == generation else { return }
                closeSocket()
                generation += 1
                phase = .locked
                lastError = "Locked. Unlock to connect."
            } catch {
                guard gen == generation else { return }
                closeSocket()
                generation += 1
                phase = .failed(error.localizedDescription)
            }
        }
    }

    // MARK: Failure and retry

    private func failed(_ reason: String) {
        closeSocket()
        generation += 1
        notifyLost()
        switch phase {
        case .revoked, .failed, .locked: return
        default: break
        }
        if lastError == nil || phase != .authenticating { lastError = reason }
        let delay = Self.backoff[min(retryIndex, Self.backoff.count - 1)]
        retryIndex += 1
        phase = .waiting(until: Date().addingTimeInterval(delay))
        let gen = generation
        retryTask = Task {
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, gen == generation else { return }
            connect()
        }
    }

    private func notifyLost() {
        for entry in sinks.values { entry.sink?.connectionLost() }
        screenSink?.connectionLost()
    }

    private func startPinging() {
        pingTask?.cancel()
        let gen = generation
        pingTask = Task {
            while !Task.isCancelled, gen == generation {
                try? await Task.sleep(for: .seconds(Self.pingInterval))
                guard !Task.isCancelled, gen == generation else { return }
                if Date().timeIntervalSince(lastReceived) > Self.silenceLimit {
                    failed("The Mac stopped answering")
                    return
                }
                send(ClientMessage(type: "ping"))
            }
        }
    }

    private static func describe(_ error: Error, closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) -> String {
        if let reason, let text = String(data: reason, encoding: .utf8), !text.isEmpty { return text }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorNotConnectedToInternet: return "No network connection"
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return "Can't find the Mac. Is Tailscale connected?"
            case NSURLErrorTimedOut, NSURLErrorCannotConnectToHost: return "The Mac isn't answering. It may be asleep or offline."
            case NSURLErrorBadServerResponse: return "The Mac refused the connection. Is remote access on in Notchy?"
            default: break
            }
        }
        if closeCode != .invalid { return "Connection closed (\(closeCode.rawValue))" }
        return error.localizedDescription
    }

    // MARK: Sending

    func send(_ message: ClientMessage) {
        guard let socket, let data = try? JSONEncoder().encode(message),
              let text = String(data: data, encoding: .utf8) else { return }
        socket.send(.string(text)) { _ in }
    }

    func sendInput(tab: UUID, bytes: Data) {
        guard let socket, isReady else { return }
        guard scope != "view" else {
            showNotice("This iPhone is paired as view-only.")
            return
        }
        socket.send(.data(RemoteProtocol.binaryFrame(tab: tab, payload: bytes))) { _ in }
    }

    func register(_ sink: TerminalSink, for tab: UUID) {
        sinks = sinks.filter { $0.value.sink != nil }
        sinks[tab] = WeakSink(sink: sink)
        #if DEBUG
        if DebugDemo.isEnabled && pairingId == DebugDemo.pairingId {
            Task {
                try? await Task.sleep(for: .milliseconds(300))
                sinks[tab]?.sink?.handleSnapshot(DebugDemo.snapshot(tab: tab))
            }
        }
        #endif
    }

    func unregister(tab: UUID, sink: TerminalSink) {
        if sinks[tab]?.sink === sink { sinks[tab] = nil }
    }

    // MARK: Requests

    func startTab(_ tab: UUID) {
        var message = ClientMessage(type: "tab.start")
        message.tab = tab
        send(message)
    }

    func sendScreenInput(_ input: RemoteScreenInput) {
        var message = ClientMessage(type: "screen.input")
        message.input = input
        send(message)
    }

    /// Closes the tab on the Mac, like its close button there.
    func closeTab(_ tab: UUID) {
        var message = ClientMessage(type: "tab.close")
        message.tab = tab
        send(message)
    }

    func createTab(groupId: UUID?) {
        var message = ClientMessage(type: "tab.create")
        message.groupId = groupId
        send(message)
    }

    func setKeepAwake(_ value: String) {
        var message = ClientMessage(type: "keepAwake.set")
        message.keepAwake = value
        send(message)
    }

    func setRemoteReady(_ on: Bool) {
        var message = ClientMessage(type: "remoteReady.set")
        message.on = on
        send(message)
    }

    func requestInstall() {
        send(ClientMessage(type: "install.request"))
    }
}
