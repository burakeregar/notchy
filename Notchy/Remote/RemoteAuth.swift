import Foundation
import CryptoKit

/// A phone or browser that has paired with this Mac.
struct RemoteDevice: Codable, Identifiable, Equatable {
    let id: String
    var name: String
    /// "ios" or "web".
    var platform: String
    /// Base64 X9.63 P-256 public key.
    var publicKey: String
    /// "full" or "view".
    var scope: String
    var pairedAt: Date
    var lastSeenAt: Date?
    /// The Tailscale login that paired it.
    var ownerLogin: String?

    var canControl: Bool { scope == "full" }
}

/// Paired devices, in a 0600 JSON file under Application Support.
/// Public keys aren't secret; the file mode keeps other macOS users (and sandboxed
/// apps, which can't see this folder) from adding their own.
@Observable
final class RemoteDeviceStore {
    private(set) var devices: [RemoteDevice] = []
    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private var saveScheduled = false

    init(fileURL: URL) {
        self.fileURL = fileURL
        load()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        devices = (try? decoder.decode([RemoteDevice].self, from: data)) ?? []
    }

    func device(id: String) -> RemoteDevice? {
        devices.first { $0.id == id }
    }

    func add(_ device: RemoteDevice) {
        devices.append(device)
        saveNow()
    }

    func remove(id: String) {
        devices.removeAll { $0.id == id }
        saveNow()
    }

    func rename(id: String, to name: String) {
        guard let index = devices.firstIndex(where: { $0.id == id }) else { return }
        devices[index].name = name
        saveNow()
    }

    func touch(id: String) {
        guard let index = devices.firstIndex(where: { $0.id == id }) else { return }
        devices[index].lastSeenAt = Date()
        // Connections come and go; a few seconds' delay costs nothing.
        guard !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.saveScheduled = false
            self?.saveNow()
        }
    }

    private func saveNow() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(devices) else { return }
        let directory = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temp = directory.appendingPathComponent(".\(fileURL.lastPathComponent).tmp")
        do {
            try data.write(to: temp, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
            _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: temp)
        } catch {
            Log.error("Could not save remote devices: \(error.localizedDescription)", category: "remote")
        }
    }
}

enum PairingError: Error {
    case invalidCode
    case tooManyAttempts

    var code: String {
        switch self {
        case .invalidCode: return "invalid_code"
        case .tooManyAttempts: return "too_many_attempts"
        }
    }

    var message: String {
        switch self {
        case .invalidCode: return "That code is wrong, already used or expired. Create a new one on the Mac."
        case .tooManyAttempts: return "Too many wrong codes. Create a new one on the Mac."
        }
    }
}

/// One active pairing code at a time: single use, 5 minutes, 5 wrong attempts.
@Observable
final class PairingCodes {
    private(set) var code: String?
    private(set) var expiresAt: Date?
    /// What the device paired with this code may do; chosen on the Mac, never by the client.
    private(set) var scope = "full"
    @ObservationIgnored private var attempts = 0
    @ObservationIgnored private var recentRequests: [Date] = []

    static let lifetime: TimeInterval = 5 * 60
    static let maxAttempts = 5

    var isActive: Bool {
        guard let expiresAt, code != nil else { return false }
        return expiresAt > Date()
    }

    @discardableResult
    func create(scope: String = "full") -> String {
        self.scope = scope == "view" ? "view" : "full"
        var generator = SystemRandomNumberGenerator()
        let alphabet = RemoteProtocol.pairingAlphabet
        let newCode = String((0..<10).map { _ in alphabet[Int(generator.next(upperBound: UInt32(alphabet.count)))] })
        code = newCode
        expiresAt = Date().addingTimeInterval(Self.lifetime)
        attempts = 0
        RemoteAudit.log("pairing code created (\(self.scope))")
        return newCode
    }

    func cancel() {
        code = nil
        expiresAt = nil
    }

    /// Checks and, on success, burns the code and returns its scope.
    func consume(_ input: String) -> Result<String, PairingError> {
        let now = Date()
        recentRequests = recentRequests.filter { now.timeIntervalSince($0) < 60 } + [now]
        guard recentRequests.count <= 20 else { return .failure(.tooManyAttempts) }
        guard let code, let expiresAt, expiresAt > now else {
            cancel()
            return .failure(.invalidCode)
        }
        let normalized = RemoteProtocol.normalizePairingCode(input)
        // Constant-time comparison.
        let a = Array(normalized.utf8), b = Array(code.utf8)
        var diff = a.count ^ b.count
        for i in 0..<min(a.count, b.count) { diff |= Int(a[i] ^ b[i]) }
        if diff == 0 {
            let scope = self.scope
            cancel()
            return .success(scope)
        }
        attempts += 1
        if attempts >= Self.maxAttempts {
            cancel()
            RemoteAudit.log("pairing code burned after \(Self.maxAttempts) wrong attempts")
            return .failure(.tooManyAttempts)
        }
        return .failure(.invalidCode)
    }
}

/// This Mac's own P-256 key. Clients pin its public key when they pair and check its
/// signature on every handshake, so a process that takes over the local port while
/// Notchy isn't running can't pass itself off as this Mac.
final class RemoteServerIdentity {
    let privateKey: P256.Signing.PrivateKey

    init(fileURL: URL) {
        if let data = try? Data(contentsOf: fileURL), let key = try? P256.Signing.PrivateKey(rawRepresentation: data) {
            privateKey = key
            return
        }
        let key = P256.Signing.PrivateKey()
        privateKey = key
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temp = fileURL.appendingPathExtension("tmp")
        FileManager.default.createFile(atPath: temp.path, contents: key.rawRepresentation, attributes: [.posixPermissions: 0o600])
        _ = try? FileManager.default.replaceItemAt(fileURL, withItemAt: temp)
    }

    var publicKeyBase64: String { privateKey.publicKey.x963Representation.base64EncodedString() }

    func sign(_ message: Data) -> String? {
        (try? privateKey.signature(for: message))?.rawRepresentation.base64EncodedString()
    }
}

enum RemoteCrypto {
    static func randomNonce() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        var generator = SystemRandomNumberGenerator()
        for i in 0..<bytes.count { bytes[i] = UInt8.random(in: 0...255, using: &generator) }
        return Data(bytes).base64EncodedString()
    }

    static func newDeviceId() -> String {
        UUID().uuidString.lowercased()
    }

    static func isValidPublicKey(_ base64: String) -> Bool {
        guard let data = Data(base64Encoded: base64) else { return false }
        return (try? P256.Signing.PublicKey(x963Representation: data)) != nil
    }

    static func verify(signature base64Signature: String, publicKey base64Key: String, message: Data) -> Bool {
        guard let keyData = Data(base64Encoded: base64Key),
              let signatureData = Data(base64Encoded: base64Signature),
              let key = try? P256.Signing.PublicKey(x963Representation: keyData) else { return false }
        if let signature = try? P256.Signing.ECDSASignature(rawRepresentation: signatureData),
           key.isValidSignature(signature, for: message) {
            return true
        }
        // Also accept DER, in case a client library produces it.
        if let signature = try? P256.Signing.ECDSASignature(derRepresentation: signatureData) {
            return key.isValidSignature(signature, for: message)
        }
        return false
    }

    /// Random URL-safe token.
    static func token(bytes count: Int = 24) -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Who connected, when, and how much was sent. Never keystrokes, terminal text or codes.
enum RemoteAudit {
    static var fileURL: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Notchy/remote.log")

    private static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    /// One line per event: control characters (newlines included) can't forge extra lines.
    private static func clean(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? "?" : $0 }))
    }

    static func log(_ event: String, device: RemoteDevice? = nil, login: String? = nil) {
        var line = formatter.string(from: Date()) + " " + clean(event)
        if let device { line += " device=\(clean(device.name).replacingOccurrences(of: " ", with: "_"))(\(device.id.prefix(8)),\(clean(device.platform)))" }
        if let login { line += " login=\(clean(login))" }
        line += "\n"
        let fm = FileManager.default
        try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let attributes = try? fm.attributesOfItem(atPath: fileURL.path),
           let size = attributes[.size] as? Int, size > 1_000_000 {
            let old = fileURL.deletingPathExtension().appendingPathExtension("1.log")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: fileURL, to: old)
        }
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: fileURL)
        }
    }
}
