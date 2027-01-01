import CryptoKit
import Foundation
import LocalAuthentication
import Observation

/// Asks for Face ID (or the passcode) at most once per `reuseWindow`.
///
/// It keeps one evaluated `LAContext` and hands it to every Secure Enclave signature in that
/// window. If the system still asks more often, that's acceptable: the key's own access
/// control always has the last word.
@Observable
final class BiometricGate {
    static let shared = BiometricGate()
    static let reuseWindow: TimeInterval = 30 * 60

    /// Shown as an overlay over the content: the window expired while the app was away.
    private(set) var isLocked = false
    private(set) var isEvaluating = false

    @ObservationIgnored private var context: LAContext?
    @ObservationIgnored private var evaluatedAt: Date?
    @ObservationIgnored private var inFlight: Task<Void, Error>?

    enum GateError: LocalizedError {
        case cancelled(String)
        var errorDescription: String? {
            switch self {
            case .cancelled(let text): text
            }
        }
    }

    /// Whether any pairing uses a key that needs the device owner.
    var isRequired: Bool {
        SecureEnclave.isAvailable && PairingStore.shared.pairings.contains { $0.keyKind == .secureEnclave && !$0.revoked }
    }

    var isValid: Bool {
        guard context != nil, let evaluatedAt else { return false }
        return Date().timeIntervalSince(evaluatedAt) < Self.reuseWindow
    }

    /// An evaluated context, asking for Face ID first if the window has expired.
    func authenticatedContext() async throws -> LAContext {
        if isValid, let context { return context }
        if let inFlight {
            try await inFlight.value
        } else {
            let task = Task { try await self.evaluate() }
            inFlight = task
            defer { inFlight = nil }
            try await task.value
        }
        guard let context else { throw GateError.cancelled("Not unlocked") }
        return context
    }

    private func evaluate() async throws {
        invalidate()
        isEvaluating = true
        defer { isEvaluating = false }
        let newContext = LAContext()
        newContext.localizedCancelTitle = "Not Now"
        do {
            let ok = try await newContext.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Unlock the connection to your Mac")
            guard ok else { throw GateError.cancelled("Not unlocked") }
        } catch let error as LAError {
            isLocked = isRequired
            throw GateError.cancelled(error.code == .userCancel || error.code == .appCancel || error.code == .systemCancel
                ? "Locked. Unlock to connect."
                : error.localizedDescription)
        }
        context = newContext
        evaluatedAt = Date()
        isLocked = false
    }

    func invalidate() {
        context?.invalidate()
        context = nil
        evaluatedAt = nil
    }

    /// Called when the app returns to the foreground.
    func refreshLockState() {
        if isValid || !isRequired {
            isLocked = false
        } else {
            invalidate()
            isLocked = true
        }
    }

    /// The lock overlay's Unlock button.
    @discardableResult
    func unlock() async -> Bool {
        do {
            _ = try await authenticatedContext()
            return true
        } catch {
            return false
        }
    }
}
