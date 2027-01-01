import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// Where a pairing's private key lives.
nonisolated enum DeviceKeyKind: String, Codable, Sendable {
    /// Secure Enclave key that needs the device owner (Face ID or passcode) for each use.
    case secureEnclave
    /// Software key in the Keychain, only where there is no Secure Enclave (the simulator).
    case software
}

/// The P-256 key that identifies this iPhone to one Mac. Each pairing has its own key, so
/// revoking one Mac's pairing leaves the others alone.
///
/// The Secure Enclave key can't leave the chip: what the Keychain holds is its
/// `dataRepresentation`, an encrypted blob only this device's Secure Enclave can use.
nonisolated enum DeviceKey {
    enum KeyError: LocalizedError {
        case missing
        case accessControl(String)

        var errorDescription: String? {
            switch self {
            case .missing: "This pairing's key is missing from the Keychain. Pair again."
            case .accessControl(let text): "Couldn't create the key's access control: \(text)"
            }
        }
    }

    private static func account(_ reference: String) -> String { "devicekey.\(reference)" }

    /// Creates and stores a key. Returns its kind and the public key in X9.63 form.
    static func create(reference: String) throws -> (kind: DeviceKeyKind, publicKey: Data) {
        #if targetEnvironment(simulator)
        // The simulator claims a Secure Enclave but can't create a key that needs user presence.
        let useSecureEnclave = false
        #else
        let useSecureEnclave = SecureEnclave.isAvailable
        #endif
        if useSecureEnclave {
            var error: Unmanaged<CFError>?
            // userPresence, not biometryCurrentSet: re-enrolling Face ID must not make the key
            // unusable (that would be a lockout). The passcode also works as a fallback.
            guard let access = SecAccessControlCreateWithFlags(
                nil,
                kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                [.privateKeyUsage, .userPresence],
                &error
            ) else {
                let text = error.map { ($0.takeRetainedValue() as Error).localizedDescription } ?? "unknown error"
                throw KeyError.accessControl(text)
            }
            let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access)
            try KeychainStore.set(key.dataRepresentation, account: account(reference))
            return (.secureEnclave, key.publicKey.x963Representation)
        } else {
            let key = P256.Signing.PrivateKey()
            try KeychainStore.set(key.rawRepresentation, account: account(reference))
            return (.software, key.publicKey.x963Representation)
        }
    }

    /// Signs `message` (ECDSA P-256, SHA-256) and returns the raw r‖s signature (64 bytes).
    /// A Secure Enclave key uses `context`, which should already be evaluated, so the system
    /// doesn't ask for Face ID again. It may still block while the system asks, so call it
    /// off the main thread.
    static func sign(_ message: Data, reference: String, kind: DeviceKeyKind, context: LAContext?) throws -> Data {
        guard let stored = KeychainStore.get(account: account(reference)) else { throw KeyError.missing }
        switch kind {
        case .secureEnclave:
            let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: stored, authenticationContext: context)
            return try key.signature(for: message).rawRepresentation
        case .software:
            let key = try P256.Signing.PrivateKey(rawRepresentation: stored)
            return try key.signature(for: message).rawRepresentation
        }
    }

    static func delete(reference: String) {
        KeychainStore.delete(account: account(reference))
    }
}
