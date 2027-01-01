import Foundation
import UIKit

/// `POST /v1/pair`: registers a new device key with a Mac.
enum PairingClient {
    enum PairingError: LocalizedError {
        case server(code: String, message: String)
        case badResponse(Int)
        case transport(String)

        var errorDescription: String? {
            switch self {
            case .server(let code, let message):
                switch code {
                case "invalid_code": return message.isEmpty ? "That code is wrong, used or expired. Make a new one on the Mac." : message
                case "too_many_attempts": return message.isEmpty ? "Too many wrong codes. Make a new one on the Mac." : message
                default: return message.isEmpty ? "The Mac refused the pairing (\(code))." : message
                }
            case .badResponse(let status):
                return "Unexpected answer from the Mac (HTTP \(status)). Is this the Notchy address?"
            case .transport(let text):
                return "Couldn't reach the Mac: \(text)\nCheck that Tailscale is connected on this iPhone and that remote access is on in Notchy."
            }
        }
    }

    private struct ErrorBody: Decodable {
        var error: String
        var message: String?
    }

    /// Creates a key, registers it, and returns the new pairing. `replacing` keeps that
    /// pairing's id and settings (used after a revocation) and drops its old key.
    static func pair(target: URL, code: String, replacing old: Pairing?) async throws -> Pairing {
        let reference = UUID().uuidString
        let key = try DeviceKey.create(reference: reference)
        do {
            let response = try await post(baseURL: target, body: PairRequest(
                code: RemoteProtocol.normalizePairingCode(code),
                publicKey: key.publicKey.base64EncodedString(),
                deviceName: UIDevice.current.name,
                platform: "ios",
                scope: "full"
            ))
            if let old { DeviceKey.delete(reference: old.keyReference) }
            return Pairing(
                id: old?.id ?? UUID(),
                macName: response.macName,
                baseURL: target,
                deviceId: response.deviceId,
                keyKind: key.kind,
                keyReference: reference,
                ownerLogin: response.ownerLogin,
                pairedAt: Date(),
                revoked: false,
                wakeRelayURL: old?.wakeRelayURL,
                macPublicKey: response.macPublicKey
            )
        } catch {
            DeviceKey.delete(reference: reference)
            throw error
        }
    }

    private static func post(baseURL: URL, body: PairRequest) async throws -> PairResponse {
        var request = URLRequest(url: baseURL.appending(path: "v1/pair"))
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw PairingError.transport(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 200, let decoded = try? JSONDecoder().decode(PairResponse.self, from: data) {
            return decoded
        }
        if let body = try? JSONDecoder().decode(ErrorBody.self, from: data) {
            throw PairingError.server(code: body.error, message: body.message ?? "")
        }
        throw PairingError.badResponse(status)
    }
}
