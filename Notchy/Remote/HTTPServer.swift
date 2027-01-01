import Foundation
import Network
import CryptoKit

// A deliberately small HTTP/1.1 + WebSocket server for the remote access feature.
// It listens on 127.0.0.1 only (tailscale serve is the only way in from outside)
// and runs entirely on the main queue: requests are tiny, and terminal output,
// which is the bulk of the traffic, is produced on the main thread anyway.

struct HTTPRequest {
    let method: String
    /// Path without the query string, percent-decoded.
    let path: String
    let query: [String: String]
    /// Lowercased header names. Repeated headers are joined with ", ".
    let headers: [String: String]
    let body: Data

    func header(_ name: String) -> String? { headers[name.lowercased()] }
    func hasHeader(_ name: String) -> Bool { headers[name.lowercased()] != nil }
}

struct HTTPResponse {
    var status: Int
    var headers: [String: String] = [:]
    var body: Data = Data()
    /// Streamed from disk instead of `body` (large files such as the iOS build).
    var file: URL?

    static func text(_ status: Int, _ text: String) -> HTTPResponse {
        HTTPResponse(status: status, headers: ["Content-Type": "text/plain; charset=utf-8"], body: Data(text.utf8))
    }

    static func json<T: Encodable>(_ status: Int, _ value: T) -> HTTPResponse {
        let encoder = JSONEncoder()
        let body = (try? encoder.encode(value)) ?? Data("{}".utf8)
        return HTTPResponse(status: status, headers: ["Content-Type": "application/json"], body: body)
    }

    static func error(_ status: Int, code: String, message: String) -> HTTPResponse {
        json(status, ["error": code, "message": message])
    }
}

enum HTTPRouteResult {
    case response(HTTPResponse)
    /// Accept the WebSocket upgrade and hand over the connection.
    case upgrade((WebSocketConnection) -> Void)
}

final class HTTPServer {
    typealias Handler = (HTTPRequest) -> HTTPRouteResult

    private var listener: NWListener?
    private var connections: [ObjectIdentifier: HTTPConnection] = [:]
    var handler: Handler?
    /// Called once the listener is ready, with the port it got.
    var onReady: ((UInt16) -> Void)?
    var onFailure: ((Error) -> Void)?

    /// - Parameter port: 0 picks a free port.
    func start(port: UInt16) throws {
        stop()
        let parameters = NWParameters.tcp
        // Lets a relaunch reopen the port while old connections sit in TIME_WAIT; a second
        // listener still can't bind it while this one is open (checked on macOS 26).
        parameters.allowLocalEndpointReuse = true
        parameters.acceptLocalOnly = true
        let nwPort = NWEndpoint.Port(rawValue: port) ?? .any
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host("127.0.0.1"), port: nwPort)
        let listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch state {
                case .ready:
                    if let port = self.listener?.port?.rawValue { self.onReady?(port) }
                case .failed(let error):
                    self.onFailure?(error)
                    self.stop()
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated { self?.accept(connection) }
        }
        listener.start(queue: .main)
        self.listener = listener
    }

    func stop() {
        listener?.cancel()
        listener = nil
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
    }

    /// Open HTTP connections (not counting upgraded WebSockets, which the server limits).
    static let maxConnections = 64

    private func accept(_ connection: NWConnection) {
        guard connections.count < Self.maxConnections else {
            connection.cancel()
            return
        }
        let http = HTTPConnection(connection: connection)
        let key = ObjectIdentifier(http)
        connections[key] = http
        http.handler = { [weak self] request in
            self?.handler?(request) ?? .response(.text(503, "Unavailable"))
        }
        http.onFinished = { [weak self] in
            self?.connections.removeValue(forKey: key)
        }
        http.start()
    }
}

/// One TCP connection: reads a request, answers it, then closes (or upgrades).
final class HTTPConnection {
    private let connection: NWConnection
    private var buffer = Data()
    private var finished = false
    var handler: ((HTTPRequest) -> HTTPRouteResult)?
    var onFinished: (() -> Void)?

    private static let maxHeaderBytes = 32 * 1024
    private static let maxBodyBytes = 1024 * 1024

    init(connection: NWConnection) {
        self.connection = connection
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                switch state {
                case .failed, .cancelled: self?.finish()
                default: break
                }
            }
        }
        connection.start(queue: .main)
        receive()
        // Don't let a client hold a connection open without finishing its request.
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, !self.finished, !self.handedOff, !self.parsedRequest else { return }
            self.cancel()
        }
    }

    private var handedOff = false
    private var parsedRequest = false

    func cancel() {
        connection.cancel()
        finish()
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        onFinished?()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self, !self.handedOff else { return }
                if let data { self.buffer.append(data) }
                if self.tryParse() { return }
                if isComplete || error != nil {
                    self.cancel()
                    return
                }
                self.receive()
            }
        }
    }

    /// Returns true once a full request has been handled (no more reads needed).
    private func tryParse() -> Bool {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerEnd = buffer.range(of: separator) else {
            if buffer.count > Self.maxHeaderBytes {
                respond(.text(431, "Request header too large"))
                return true
            }
            return false
        }
        guard let headerText = String(data: buffer[buffer.startIndex..<headerEnd.lowerBound], encoding: .utf8) else {
            respond(.text(400, "Bad request"))
            return true
        }
        var lines = headerText.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard requestLine.count >= 2 else {
            respond(.text(400, "Bad request"))
            return true
        }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if let existing = headers[name] {
                headers[name] = existing + ", " + value
            } else {
                headers[name] = value
            }
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        guard length >= 0, length <= Self.maxBodyBytes else {
            respond(.text(413, "Payload too large"))
            return true
        }
        let bodyStart = headerEnd.upperBound
        guard buffer.count - (bodyStart - buffer.startIndex) >= length else { return false }
        let body = buffer.subdata(in: bodyStart ..< bodyStart + length)
        let remainder = buffer.subdata(in: bodyStart + length ..< buffer.endIndex)

        let target = String(requestLine[1])
        var path = target
        var query: [String: String] = [:]
        if let q = target.firstIndex(of: "?") {
            path = String(target[..<q])
            for pair in target[target.index(after: q)...].split(separator: "&") {
                // "=" alone splits into nothing when empty pieces are dropped, so keep them.
                let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                let rawKey = parts.first ?? ""
                let key = rawKey.removingPercentEncoding ?? rawKey
                let value = parts.count > 1 ? (parts[1].replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? parts[1]) : ""
                query[key] = value
            }
        }
        path = path.removingPercentEncoding ?? path
        let request = HTTPRequest(method: String(requestLine[0]).uppercased(), path: path, query: query, headers: headers, body: body)
        parsedRequest = true

        switch handler?(request) ?? .response(.text(503, "Unavailable")) {
        case .response(let response):
            respond(response)
        case .upgrade(let accept):
            upgrade(request: request, remainder: remainder, accept: accept)
        }
        return true
    }

    private func upgrade(request: HTTPRequest, remainder: Data, accept: (WebSocketConnection) -> Void) {
        guard request.method == "GET",
              request.header("upgrade")?.lowercased() == "websocket",
              let key = request.header("sec-websocket-key"),
              request.header("sec-websocket-version") == "13" else {
            respond(.text(400, "Expected a WebSocket upgrade"))
            return
        }
        let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
        let acceptValue = Data(digest).base64EncodedString()
        let head = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(acceptValue)\r\n\r\n"
        handedOff = true
        connection.stateUpdateHandler = nil
        let socket = WebSocketConnection(connection: connection, initialBuffer: remainder)
        connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
        finish() // the server no longer tracks it; the WebSocket owner does
        accept(socket)
        socket.start()
    }

    private func respond(_ response: HTTPResponse) {
        var response = response
        var fileSize: UInt64 = 0
        var fileHandle: FileHandle?
        if let file = response.file {
            if let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
               let size = attributes[.size] as? UInt64,
               let handle = try? FileHandle(forReadingFrom: file) {
                fileSize = size
                fileHandle = handle
            } else {
                response = .text(404, "Not found")
            }
        }
        let length = fileHandle != nil ? fileSize : UInt64(response.body.count)
        var head = "HTTP/1.1 \(response.status) \(Self.reason(response.status))\r\n"
        var headers = response.headers
        headers["Content-Length"] = String(length)
        headers["Connection"] = "close"
        headers["Cache-Control"] = headers["Cache-Control"] ?? "no-store"
        headers["X-Content-Type-Options"] = "nosniff"
        headers["Referrer-Policy"] = "no-referrer"
        for (name, value) in headers.sorted(by: { $0.key < $1.key }) {
            head += "\(name): \(value)\r\n"
        }
        head += "\r\n"
        if let fileHandle {
            connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
            sendFileChunk(fileHandle)
        } else {
            connection.send(content: Data(head.utf8) + response.body, isComplete: true, completion: .contentProcessed { [weak self] _ in
                MainActor.assumeIsolated { self?.closeAfterSend() }
            })
        }
    }

    private func sendFileChunk(_ handle: FileHandle) {
        let chunk = handle.readData(ofLength: 256 * 1024)
        if chunk.isEmpty {
            try? handle.close()
            connection.send(content: nil, isComplete: true, completion: .contentProcessed { [weak self] _ in
                MainActor.assumeIsolated { self?.closeAfterSend() }
            })
            return
        }
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            MainActor.assumeIsolated {
                guard let self else { return }
                if error != nil {
                    try? handle.close()
                    self.cancel()
                } else {
                    self.sendFileChunk(handle)
                }
            }
        })
    }

    private func closeAfterSend() {
        // Give the peer a moment to read before the FIN.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.cancel() }
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 101: return "Switching Protocols"
        case 204: return "No Content"
        case 301: return "Moved Permanently"
        case 302: return "Found"
        case 400: return "Bad Request"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 409: return "Conflict"
        case 413: return "Payload Too Large"
        case 429: return "Too Many Requests"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default: return "Status"
        }
    }
}

/// Server side of a WebSocket (RFC 6455): unmasked frames out, masked frames in.
final class WebSocketConnection {
    private let connection: NWConnection
    private var buffer: Data
    private var fragments = Data()
    private var fragmentOpcode: UInt8 = 0
    private(set) var isOpen = true

    var onText: ((String) -> Void)?
    var onBinary: ((Data) -> Void)?
    var onClose: (() -> Void)?
    /// Called when the amount of unsent data drops below `lowWatermark` after having been above it.
    var onDrain: (() -> Void)?

    /// Bytes handed to the network but not yet processed by it.
    private(set) var pendingBytes = 0
    private var wasAboveLowWatermark = false
    static let lowWatermark = 256 * 1024
    /// Largest message accepted. The server lowers it until the client has authenticated.
    var maxMessageBytes = 8 * 1024 * 1024
    /// A peer that stops reading is dropped once this much is queued for it.
    static let maxPendingBytes = 24 * 1024 * 1024

    init(connection: NWConnection, initialBuffer: Data) {
        self.connection = connection
        self.buffer = initialBuffer
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                switch state {
                case .failed, .cancelled: self?.closed()
                default: break
                }
            }
        }
        processBuffer()
        receive()
    }

    func send(text: String) { sendFrame(opcode: 0x1, payload: Data(text.utf8)) }
    func send(binary: Data) { sendFrame(opcode: 0x2, payload: binary) }

    func send<T: Encodable>(json value: T) {
        guard let data = try? JSONEncoder().encode(value), let text = String(data: data, encoding: .utf8) else { return }
        send(text: text)
    }

    func close(code: UInt16 = 1000, reason: String = "") {
        guard isOpen else { return }
        var payload = Data([UInt8(code >> 8), UInt8(code & 0xff)])
        payload.append(Data(reason.utf8.prefix(120)))
        // Queued after any messages already sent (such as the error explaining why),
        // then the connection is cancelled once the close frame is out.
        // The connection is captured strongly: the owner usually lets go of this object in onClose.
        let connection = self.connection
        sendFrame(opcode: 0x8, payload: payload) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { connection.cancel() }
        }
        closed(cancel: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { connection.cancel() }
    }

    private func closed(cancel: Bool = true) {
        guard isOpen else { return }
        isOpen = false
        onClose?()
        onClose = nil
        if cancel { connection.cancel() }
    }

    private func sendFrame(opcode: UInt8, payload: Data, sent: (() -> Void)? = nil) {
        guard isOpen || opcode == 0x8 else { return }
        if opcode != 0x8, pendingBytes > Self.maxPendingBytes {
            close(code: 1008, reason: "Not reading")
            return
        }
        var frame = Data()
        frame.append(0x80 | opcode)
        let count = payload.count
        if count < 126 {
            frame.append(UInt8(count))
        } else if count <= 0xffff {
            frame.append(126)
            frame.append(UInt8(count >> 8))
            frame.append(UInt8(count & 0xff))
        } else {
            frame.append(127)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((UInt64(count) >> UInt64(shift)) & 0xff))
            }
        }
        frame.append(payload)
        let size = frame.count
        pendingBytes += size
        if pendingBytes > Self.lowWatermark { wasAboveLowWatermark = true }
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            MainActor.assumeIsolated {
                sent?()
                guard let self else { return }
                self.pendingBytes -= size
                if error != nil {
                    self.closed()
                    return
                }
                if self.wasAboveLowWatermark, self.pendingBytes < Self.lowWatermark {
                    self.wasAboveLowWatermark = false
                    self.onDrain?()
                }
            }
        })
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self, self.isOpen else { return }
                if let data { self.buffer.append(data) }
                self.processBuffer()
                if isComplete || error != nil {
                    self.closed()
                    return
                }
                if self.isOpen { self.receive() }
            }
        }
    }

    private func processBuffer() {
        while isOpen {
            let bytes = [UInt8](buffer.prefix(14))
            guard bytes.count >= 2 else { return }
            let fin = bytes[0] & 0x80 != 0
            let opcode = bytes[0] & 0x0f
            let masked = bytes[1] & 0x80 != 0
            var length = UInt64(bytes[1] & 0x7f)
            var offset = 2
            if length == 126 {
                guard bytes.count >= 4 else { return }
                length = UInt64(bytes[2]) << 8 | UInt64(bytes[3])
                offset = 4
            } else if length == 127 {
                guard bytes.count >= 10 else { return }
                length = 0
                for i in 2..<10 { length = length << 8 | UInt64(bytes[i]) }
                offset = 10
            }
            guard masked else {
                close(code: 1002, reason: "Client frames must be masked")
                return
            }
            guard length <= UInt64(maxMessageBytes) else {
                close(code: 1009, reason: "Message too big")
                return
            }
            // RFC 6455: control frames carry at most 125 bytes and are never fragmented.
            if opcode & 0x8 != 0, length > 125 || !fin {
                close(code: 1002, reason: "Bad control frame")
                return
            }
            guard bytes.count >= offset + 4 || buffer.count >= offset + 4 else { return }
            let total = offset + 4 + Int(length)
            guard buffer.count >= total else { return }
            let start = buffer.startIndex
            let mask = [UInt8](buffer[start + offset ..< start + offset + 4])
            var payload = [UInt8](buffer[start + offset + 4 ..< start + total])
            for i in 0..<payload.count { payload[i] ^= mask[i & 3] }
            buffer.removeSubrange(start ..< start + total)
            handleFrame(fin: fin, opcode: opcode, payload: Data(payload))
        }
    }

    private func handleFrame(fin: Bool, opcode: UInt8, payload: Data) {
        switch opcode {
        case 0x0: // continuation
            fragments.append(payload)
            guard fragments.count <= maxMessageBytes else {
                close(code: 1009, reason: "Message too big")
                return
            }
            if fin {
                deliver(opcode: fragmentOpcode, payload: fragments)
                fragments = Data()
            }
        case 0x1, 0x2:
            if fin {
                deliver(opcode: opcode, payload: payload)
            } else {
                fragmentOpcode = opcode
                fragments = payload
            }
        case 0x8:
            close()
        case 0x9:
            sendFrame(opcode: 0xA, payload: payload)
        case 0xA:
            break
        default:
            close(code: 1002, reason: "Unknown opcode")
        }
    }

    private func deliver(opcode: UInt8, payload: Data) {
        if opcode == 0x1 {
            guard let text = String(data: payload, encoding: .utf8) else {
                close(code: 1007, reason: "Invalid UTF-8")
                return
            }
            onText?(text)
        } else {
            onBinary?(payload)
        }
    }
}
