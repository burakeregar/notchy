import Foundation
import Observation

/// One paired Mac, as stored in UserDefaults. The private key is in the Keychain
/// (`DeviceKey`), under `keyReference`.
struct Pairing: Codable, Identifiable, Hashable {
    var id: UUID
    var macName: String
    /// `https://<host>[:<port>]`, without a path. Port 443 is left out so the host we sign
    /// matches the `Host` header URLSession sends.
    var baseURL: URL
    var deviceId: String
    var keyKind: DeviceKeyKind
    var keyReference: String
    var ownerLogin: String?
    var pairedAt: Date
    /// The Mac answered `unknown_device`: it no longer knows this key.
    var revoked: Bool = false
    /// Optional Wake-on-LAN relay on the home network. Its secret is in the Keychain.
    var wakeRelayURL: String?
    /// The Mac's identity key from pairing (P-256, X9.63, base64). Every handshake must be
    /// signed with it, so something else answering at this address can't pose as the Mac.
    var macPublicKey: String?

    /// Host plus `:port` when the URL has one: exactly the `Host` header, which is part of
    /// the signed challenge.
    var hostHeader: String {
        let components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        let host = components?.host ?? baseURL.absoluteString
        if let port = components?.port { return "\(host):\(port)" }
        return host
    }

    var webSocketURL: URL {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        // Plain http only ever comes from the Debug-only loopback test pairing.
        components.scheme = baseURL.scheme == "http" ? "ws" : "wss"
        components.path = "/v1/ws"
        return components.url!
    }

    var relaySecretAccount: String { "relay.\(id.uuidString)" }

    var wakeRelaySecret: String? { KeychainStore.string(account: relaySecretAccount) }

    var hasWakeRelay: Bool {
        guard let url = wakeRelayURL, !url.isEmpty else { return false }
        return wakeRelaySecret?.isEmpty == false
    }
}

extension Pairing {
    /// What a pairing QR code or a typed address means.
    struct Target: Equatable {
        var baseURL: URL
        var code: String?
    }

    /// Accepts `https://mac.tail1234.ts.net:8443/pair#7K3QM-X9D2A`, `mac.tail1234.ts.net:8443`,
    /// or a bare host (then port 8443, Notchy's default).
    static func parseTarget(_ raw: String) -> Target? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "https://" + text }
        guard var components = URLComponents(string: text),
              let host = components.host?.lowercased(), !host.isEmpty,
              host.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" })
        else { return nil }
        let code = components.fragment.flatMap { $0.isEmpty ? nil : RemoteProtocol.normalizePairingCode($0) }
        components.scheme = "https"
        components.host = host
        if components.port == nil { components.port = RemoteProtocol.defaultPort }
        if components.port == 443 { components.port = nil }
        components.path = ""
        components.query = nil
        components.fragment = nil
        components.user = nil
        components.password = nil
        guard let url = components.url else { return nil }
        return Target(baseURL: url, code: code)
    }
}

/// The paired Macs, persisted as JSON in UserDefaults.
@Observable
final class PairingStore {
    static let shared = PairingStore()
    private static let defaultsKey = "pairings.v1"

    private(set) var pairings: [Pairing] = []

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([Pairing].self, from: data) {
            pairings = decoded
        }
    }

    func pairing(_ id: UUID) -> Pairing? {
        pairings.first { $0.id == id }
    }

    func upsert(_ pairing: Pairing) {
        if let index = pairings.firstIndex(where: { $0.id == pairing.id }) {
            pairings[index] = pairing
        } else {
            pairings.append(pairing)
        }
        save()
    }

    func update(_ id: UUID, _ change: (inout Pairing) -> Void) {
        guard let index = pairings.firstIndex(where: { $0.id == id }) else { return }
        change(&pairings[index])
        save()
    }

    func remove(_ id: UUID) {
        guard let pairing = pairing(id) else { return }
        DeviceKey.delete(reference: pairing.keyReference)
        KeychainStore.delete(account: pairing.relaySecretAccount)
        pairings.removeAll { $0.id == id }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(pairings) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}
