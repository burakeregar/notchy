import CryptoKit
import Foundation

/// Asks the optional Wake-on-LAN relay on the home network to wake the Mac:
/// `POST <relay>/wake {"ts": <unix seconds>, "sig": hex(HMAC-SHA256(secret, "wake\n<ts>"))}`.
enum WakeRelay {
    struct Body: Encodable {
        var ts: Int
        var sig: String
    }

    static func signature(secret: String, timestamp: Int) -> String {
        let key = SymmetricKey(data: Data(secret.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data("wake\n\(timestamp)".utf8), using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    /// Returns a short result for people, or throws.
    static func wake(relayURL: String, secret: String) async throws -> String {
        var text = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "http://" + text }
        while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text + "/wake"), url.host != nil else {
            throw URLError(.badURL)
        }
        let ts = Int(Date().timeIntervalSince1970)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(Body(ts: ts, sig: signature(secret: secret, timestamp: ts)))
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let body = String(data: data.prefix(300), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if (200..<300).contains(status) {
            return body.isEmpty ? "Wake packet sent. Give the Mac a minute to rejoin the tailnet." : body
        }
        return "The relay answered HTTP \(status)" + (body.isEmpty ? "" : ": \(body)")
    }
}
