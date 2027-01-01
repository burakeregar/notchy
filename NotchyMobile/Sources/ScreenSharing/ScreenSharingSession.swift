import CoreGraphics
import Foundation
import Observation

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

    init(pairing: Pairing, suggestedUsername: String?) {
        self.pairing = pairing
        username = KeychainStore.string(account: Self.userAccount(pairing.id)) ?? suggestedUsername ?? ""
    }

    static func userAccount(_ mac: UUID) -> String { "screensharing.\(mac.uuidString).user" }
    static func passwordAccount(_ mac: UUID) -> String { "screensharing.\(mac.uuidString).password" }

    var hasSavedPassword: Bool { KeychainStore.string(account: Self.passwordAccount(pairing.id)) != nil }

    /// The Mac's Tailscale name, from the pairing.
    var host: String { pairing.baseURL.host ?? "" }

    // MARK: Connecting

    /// Connects with the saved sign-in, or shows the form.
    func start() {
        guard client == nil else { return }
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
        client?.stop()
        client = nil
        connectionId = UUID()
        hasPicture = false
        if case .connected = phase { phase = .connecting("Paused") }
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
        client?.stop()
        activePassword = password
        saveOnSuccess = save
        hasPicture = false
        phase = .connecting("Connecting to Screen Sharing…")
        let id = UUID()
        connectionId = id
        let client = VNCClient(host: host, credentials: .init(username: username, password: password)) { [weak self] event in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.handle(event, connection: id) }
            }
        }
        self.client = client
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
                #if DEBUG
                // -vncTypePassword presses Enter Password once the picture is there (for testing).
                if ProcessInfo.processInfo.arguments.contains("-vncTypePassword") {
                    Task { try? await Task.sleep(for: .seconds(1)); await enterPassword() }
                }
                #endif
            }
        case .failed(let error):
            client = nil
            if error.isAuthFailure {
                activePassword = ""
                KeychainStore.delete(account: Self.passwordAccount(pairing.id))
                password = ""
                phase = .signIn
                showNotice(error.localizedDescription)
            } else {
                phase = .failed(error.localizedDescription)
            }
        case .closed:
            if case .connected = phase {
                phase = .failed("The connection to Screen Sharing ended.")
            }
            client = nil
        }
    }

    // MARK: Unlocking

    /// Wakes the screen, then types the password and Return. Face ID first if it's due.
    func enterPassword() async {
        guard let client, case .connected = phase, !typingPassword, !activePassword.isEmpty else { return }
        do {
            _ = try await BiometricGate.shared.authenticatedContext()
        } catch {
            return
        }
        typingPassword = true
        defer { typingPassword = false }
        // Shift wakes the display and ends the screen saver without typing anything.
        client.tap(VNCKeysym.shift)
        try? await Task.sleep(for: .milliseconds(900))
        guard client === self.client else { return }
        client.type(activePassword)
        client.tap(VNCKeysym.returnKey)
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
