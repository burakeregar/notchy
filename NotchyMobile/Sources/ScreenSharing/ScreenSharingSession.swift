import CoreGraphics
import Foundation
import Observation
import UIKit

/// One Screen Sharing session per Mac, shared by the Unlock Mac screen and the Mac's screen
/// view: going back from Unlock Mac to the screen view keeps the connection (paused), since
/// macOS locks the Mac again the moment Screen Sharing disconnects. It disconnects once
/// neither screen is showing, or when the app goes to the background.
@MainActor
final class ScreenSharingStore {
    static let shared = ScreenSharingStore()

    private var sessions: [UUID: ScreenSharingSession] = [:]
    private var users: [UUID: Int] = [:]
    private var stopTasks: [UUID: Task<Void, Never>] = [:]

    private init() {
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sessions.values.forEach { $0.stop() }
            }
        }
    }

    func session(for pairing: Pairing, suggestedUsername: String?) -> ScreenSharingSession {
        if let session = sessions[pairing.id] { return session }
        let session = ScreenSharingSession(pairing: pairing, suggestedUsername: suggestedUsername)
        sessions[pairing.id] = session
        return session
    }

    func existing(_ mac: UUID) -> ScreenSharingSession? { sessions[mac] }

    /// A screen that uses the session appeared.
    func retain(_ mac: UUID) {
        users[mac, default: 0] += 1
        stopTasks[mac]?.cancel()
        stopTasks[mac] = nil
    }

    /// A screen that used it went away. The grace period covers the moment between one
    /// screen leaving and the next appearing.
    func release(_ mac: UUID) {
        users[mac] = max(0, (users[mac] ?? 0) - 1)
        guard users[mac] == 0 else { return }
        stopTasks[mac]?.cancel()
        stopTasks[mac] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let self, self.users[mac] == 0 else { return }
            self.sessions[mac]?.stop()
            self.stopTasks[mac] = nil
        }
    }
}

/// One Screen Sharing connection to a Mac, for unlocking it: sign in with the Mac account,
/// show the screen, and type the password on the lock screen. The password can be kept in
/// this iPhone's Keychain; Face ID is asked (at most every 30 minutes, like the rest of
/// the app) before it's typed.
@Observable
final class ScreenSharingSession {
    enum Phase: Equatable {
        case signIn
        case connecting(String)
        case connected
        case failed(String)
    }

    let pairing: Pairing
    private(set) var phase: Phase = .signIn
    /// True once the first picture arrived.
    private(set) var hasPicture = false
    private(set) var pixelSize = CGSize.zero
    private(set) var typingPassword = false
    /// The password was typed on this connection: disconnecting will lock the Mac again.
    private(set) var passwordSent = false
    private(set) var notice: String?

    // The sign-in form
    var username: String
    var password = ""
    var remember = true

    /// Shows each picture; set by the canvas (kept out of SwiftUI's update cycle).
    @ObservationIgnored var display: ((CGImage) -> Void)?
    @ObservationIgnored private var client: VNCClient?
    /// Tells the current connection's events from a replaced one's.
    @ObservationIgnored private var connectionId = UUID()
    @ObservationIgnored private var activePassword = ""
    @ObservationIgnored private var saveOnSuccess = false
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    /// Enter Password was pressed but the connection dropped before the password was typed
    /// (say in a switch between Wi-Fi and mobile data): type it once the picture is back.
    @ObservationIgnored private var pendingPassword = false
    /// Reconnections since the last picture, and the one waiting to start.
    @ObservationIgnored private var retries = 0
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    /// False while Unlock Mac isn't on screen: the connection stays, without pictures.
    @ObservationIgnored private var isVisible = true
    /// Notchy is asked for a display while this is true, again after each reconnect.
    @ObservationIgnored private var displayWanted = false
    @ObservationIgnored private var displayTask: Task<Void, Never>?
    private static let maxRetries = 5

    init(pairing: Pairing, suggestedUsername: String?) {
        self.pairing = pairing
        username = KeychainStore.string(account: Self.userAccount(pairing.id)) ?? suggestedUsername ?? ""
    }

    #if DEBUG
    @ObservationIgnored private static var debugPressedEnterPassword = false
    #endif

    static func userAccount(_ mac: UUID) -> String { "screensharing.\(mac.uuidString).user" }
    static func passwordAccount(_ mac: UUID) -> String { "screensharing.\(mac.uuidString).password" }

    var hasSavedPassword: Bool { KeychainStore.string(account: Self.passwordAccount(pairing.id)) != nil }

    /// The Mac's Tailscale name, from the pairing.
    var host: String { pairing.baseURL.host ?? "" }

    /// Screen Sharing's port; Debug builds take `-vncPort N` (a test server can't use 5900
    /// on a Mac whose own Screen Sharing is on).
    var port: UInt16 {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let index = args.firstIndex(of: "-vncPort"), index + 1 < args.count, let port = UInt16(args[index + 1]) { return port }
        #endif
        return 5900
    }

    // MARK: Connecting

    /// Connects with the saved sign-in, or shows the form.
    func start() {
        guard client == nil else { return }
        // A new attempt from the user (or the app coming back) gets a fresh set of retries.
        if retryTask == nil { retries = 0 }
        #if DEBUG
        // -vncSignIn <user> <password> fills in and submits the form (for testing).
        let args = ProcessInfo.processInfo.arguments
        if let index = args.firstIndex(of: "-vncSignIn"), index + 2 < args.count, activePassword.isEmpty {
            username = args[index + 1]
            password = args[index + 2]
            remember = false
            signIn()
            return
        }
        #endif
        if !activePassword.isEmpty {
            connect(password: activePassword, save: false)
        } else if let saved = KeychainStore.string(account: Self.passwordAccount(pairing.id)), !username.isEmpty {
            connect(password: saved, save: false)
        } else {
            phase = .signIn
        }
    }

    func signIn() {
        let name = username.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !password.isEmpty else { return }
        username = name
        connect(password: password, save: remember)
    }

    func stop() {
        retryTask?.cancel()
        retryTask = nil
        retries = 0
        pendingPassword = false
        passwordSent = false
        setDisplayWanted(false)
        client?.stop()
        client = nil
        connectionId = UUID()
        hasPicture = false
        if case .connected = phase { phase = .connecting("Paused") }
    }

    /// Unlock Mac appeared or went away (the connection itself is kept, see the store).
    func setVisible(_ visible: Bool) {
        isVisible = visible
        client?.setPaused(!visible)
    }

    /// Tells Notchy (when it's reachable) that the Mac needs a display to show: with the
    /// lid closed it adds a virtual one, or the picture freezes once the Mac is unlocked.
    private func setDisplayWanted(_ wanted: Bool) {
        guard wanted != displayWanted else { return }
        displayWanted = wanted
        displayTask?.cancel()
        displayTask = nil
        guard wanted else {
            if let connection = ConnectionManager.shared.connection(pairing.id), connection.isReady {
                connection.send(ClientMessage(type: "display.release"))
            }
            return
        }
        // The Notchy connection may still be signing in, or reconnect later (the Mac then
        // forgets the request): send it whenever there's a new authenticated connection.
        displayTask = Task { [weak self] in
            var sentFor = -1
            while !Task.isCancelled {
                if let self, let connection = ConnectionManager.shared.connection(self.pairing.id),
                   connection.isReady, connection.readyCount != sentFor {
                    connection.send(ClientMessage(type: "display.prepare"))
                    sentFor = connection.readyCount
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Back to the form, e.g. to use another account.
    func changeAccount() {
        stop()
        activePassword = ""
        password = ""
        phase = .signIn
    }

    func forgetPassword() {
        KeychainStore.delete(account: Self.passwordAccount(pairing.id))
        showNotice("The password is no longer saved on this iPhone.")
    }

    private func connect(password: String, save: Bool) {
        retryTask?.cancel()
        retryTask = nil
        client?.stop()
        setDisplayWanted(true)
        activePassword = password
        saveOnSuccess = save
        hasPicture = false
        phase = .connecting("Connecting to Screen Sharing…")
        let id = UUID()
        connectionId = id
        let client = VNCClient(host: host, port: port, credentials: .init(username: username, password: password)) { [weak self] event in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.handle(event, connection: id) }
            }
        }
        self.client = client
        client.setPaused(!isVisible)
        client.start()
    }

    private func handle(_ event: VNCClient.Event, connection: UUID) {
        guard connection == connectionId, client != nil else { return }
        switch event {
        case .status(let text):
            phase = .connecting(text)
        case .connected(_, let width, let height):
            pixelSize = CGSize(width: width, height: height)
            phase = .connected
            if saveOnSuccess {
                saveOnSuccess = false
                try? KeychainStore.setString(username, account: Self.userAccount(pairing.id))
                try? KeychainStore.setString(activePassword, account: Self.passwordAccount(pairing.id))
            } else {
                try? KeychainStore.setString(username, account: Self.userAccount(pairing.id))
            }
            password = ""
        case .frame(let image):
            display?(image)
            if !hasPicture {
                hasPicture = true
                retries = 0
                if pendingPassword {
                    Task { await enterPassword() }
                }
                #if DEBUG
                // -vncTypePassword presses Enter Password once the picture is there (for testing).
                if ProcessInfo.processInfo.arguments.contains("-vncTypePassword"), !Self.debugPressedEnterPassword {
                    Self.debugPressedEnterPassword = true
                    Task { try? await Task.sleep(for: .seconds(1)); await enterPassword() }
                }
                #endif
            }
        case .failed(let error):
            client = nil
            if error.isAuthFailure {
                setDisplayWanted(false)
                pendingPassword = false
                activePassword = ""
                KeychainStore.delete(account: Self.passwordAccount(pairing.id))
                password = ""
                phase = .signIn
                showNotice(error.localizedDescription)
            } else {
                reconnectOrFail(error.localizedDescription)
            }
        case .closed:
            client = nil
            reconnectOrFail("The connection to Screen Sharing ended.")
        }
    }

    /// A dropped connection is usually the network (a weak Wi-Fi handing over to mobile
    /// data), so it reconnects on its own a few times before showing the error.
    private func reconnectOrFail(_ message: String) {
        passwordSent = false
        guard retries < Self.maxRetries, !activePassword.isEmpty else {
            setDisplayWanted(false)
            pendingPassword = false
            phase = .failed(message)
            return
        }
        retries += 1
        let delay = min(8, 1 << (retries - 1)) // 1, 2, 4, 8, 8 seconds
        hasPicture = false
        phase = .connecting(pendingPassword ? "Reconnecting, then typing the password…" : "Reconnecting…")
        let id = connectionId
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.connectionId == id, self.client == nil else { return }
            self.connect(password: self.activePassword, save: false)
        }
    }

    // MARK: Unlocking

    /// Wakes the screen, then types the password and Return. Face ID first if it's due.
    func enterPassword() async {
        guard !typingPassword, !activePassword.isEmpty else { return }
        do {
            #if DEBUG
            // The simulator can't pass Face ID; -vncSkipFaceID skips it (for testing).
            if !ProcessInfo.processInfo.arguments.contains("-vncSkipFaceID") {
                _ = try await BiometricGate.shared.authenticatedContext()
            }
            #else
            _ = try await BiometricGate.shared.authenticatedContext()
            #endif
        } catch {
            pendingPassword = false
            return
        }
        // The connection can drop while Face ID is up (the phone switching networks):
        // then it's typed as soon as the reconnected picture arrives.
        guard let client, case .connected = phase, hasPicture else {
            pendingPassword = true
            return
        }
        pendingPassword = false
        typingPassword = true
        defer { typingPassword = false }
        // Shift wakes the display and ends the screen saver without typing anything.
        client.tap(VNCKeysym.shift)
        try? await Task.sleep(for: .milliseconds(900))
        guard client === self.client, case .connected = phase else {
            pendingPassword = true
            return
        }
        client.type(activePassword)
        client.tap(VNCKeysym.returnKey)
        passwordSent = true
        showNotice("Password sent. If the Mac is still locked, tap its password field and try again.")
    }

    // MARK: Input

    func click(atPixel point: CGPoint, right: Bool = false) {
        client?.click(x: Int(point.x), y: Int(point.y), right: right)
    }

    func type(_ text: String) {
        client?.type(text)
    }

    func key(_ keysym: UInt32) {
        client?.tap(keysym)
    }

    private func showNotice(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }
}
