import CommonCrypto
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import zlib

/// A client for macOS Screen Sharing (RFB 3.8), straight over Tailscale and independent of
/// Notchy, so it still works when Notchy doesn't. Its point is what Notchy's own stream can't
/// do: macOS accepts Screen Sharing's keyboard on the lock screen, so it can unlock the Mac.
///
/// Signs in with the Mac account's name and password (Apple's type 30: Diffie-Hellman, then
/// the credentials AES-encrypted with the MD5 of the shared secret), or the legacy VNC
/// password if that's all the Mac offers. The rest of the session isn't encrypted by RFB; it
/// travels inside Tailscale's WireGuard tunnel. Decodes ZRLE, Hextile, CopyRect and Raw.
nonisolated final class VNCClient: @unchecked Sendable {
    struct Credentials: Sendable {
        var username: String
        var password: String
    }

    enum Event: Sendable {
        case status(String)
        case connected(name: String, width: Int, height: Int)
        case frame(CGImage)
        case failed(VNCError)
        case closed
    }

    let host: String
    let port: UInt16
    private let credentials: Credentials
    /// Called on the client's own thread.
    private let onEvent: @Sendable (Event) -> Void

    private let lock = NSLock()
    private var socket: VNCSocket?
    private var stopped = false
    /// No pictures are asked for while paused (the view is hidden), so the connection
    /// costs nothing but keeps the Mac unlocked. Both under `lock`.
    private var paused = false
    private var updateDue = false
    private var requestSize = (width: 0, height: 0)
    private var framebuffer = VNCFramebuffer(width: 0, height: 0)
    private let inflater = VNCInflater()
    private var lastPublish = Date.distantPast

    init(host: String, port: UInt16 = 5900, credentials: Credentials, onEvent: @escaping @Sendable (Event) -> Void) {
        self.host = host
        self.port = port
        self.credentials = credentials
        self.onEvent = onEvent
    }

    func start() {
        let thread = Thread { [self] in run() }
        thread.name = "VNCClient"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    func stop() {
        lock.lock()
        stopped = true
        let socket = self.socket
        lock.unlock()
        socket?.close()
    }

    private var isStopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }

    // MARK: Input (any thread)

    /// Pointer at framebuffer pixel coordinates. `buttons`: bit 0 left, 1 middle, 2 right,
    /// 3 and 4 scroll up and down.
    func pointer(x: Int, y: Int, buttons: UInt8) {
        var message: [UInt8] = [5, buttons]
        message.appendU16(UInt16(clamping: max(0, x)))
        message.appendU16(UInt16(clamping: max(0, y)))
        send(message)
    }

    func click(x: Int, y: Int, right: Bool = false) {
        let button: UInt8 = right ? 4 : 1
        pointer(x: x, y: y, buttons: 0)
        pointer(x: x, y: y, buttons: button)
        pointer(x: x, y: y, buttons: 0)
    }

    func key(_ keysym: UInt32, down: Bool) {
        var message: [UInt8] = [4, down ? 1 : 0, 0, 0]
        message.appendU32(keysym)
        send(message)
    }

    func tap(_ keysym: UInt32) {
        key(keysym, down: true)
        key(keysym, down: false)
    }

    /// Types text as key presses. The Mac maps each character to its keyboard layout.
    func type(_ text: String) {
        for scalar in text.unicodeScalars {
            tap(VNCKeysym.forCharacter(scalar))
        }
    }

    /// Pauses or resumes pictures. Resuming asks for the whole screen, since it may have
    /// changed meanwhile.
    func setPaused(_ value: Bool) {
        lock.lock()
        let resume = paused && !value && updateDue
        paused = value
        if resume { updateDue = false }
        let size = requestSize
        lock.unlock()
        if resume { send(Self.updateRequest(incremental: false, width: size.width, height: size.height)) }
    }

    private static func updateRequest(incremental: Bool, width: Int, height: Int) -> [UInt8] {
        var message: [UInt8] = [3, incremental ? 1 : 0]
        message.appendU16(0); message.appendU16(0)
        message.appendU16(UInt16(clamping: width)); message.appendU16(UInt16(clamping: height))
        return message
    }

    private func send(_ bytes: [UInt8]) {
        lock.lock()
        let socket = self.socket
        lock.unlock()
        try? socket?.write(bytes)
    }

    // MARK: Session

    private func run() {
        do {
            try session()
        } catch let error as VNCError {
            if !isStopped { onEvent(.failed(error)) }
        } catch {
            if !isStopped { onEvent(.failed(.protocolError(error.localizedDescription))) }
        }
        lock.lock()
        let socket = self.socket
        self.socket = nil
        lock.unlock()
        socket?.close()
        onEvent(.closed)
    }

    private func session() throws {
        onEvent(.status("Connecting to Screen Sharing…"))
        let socket = try VNCSocket(host: host, port: port, timeout: 12)
        lock.lock()
        if stopped { lock.unlock(); socket.close(); return }
        self.socket = socket
        lock.unlock()
        socket.setReadTimeout(20)

        // Version
        let versionBytes = try socket.read(12)
        guard let version = String(bytes: versionBytes, encoding: .ascii), version.hasPrefix("RFB "),
              let minor = Int(version.dropFirst(8).prefix(3)), let major = Int(version.dropFirst(4).prefix(3)) else {
            throw VNCError.protocolError("This isn't a Screen Sharing server.")
        }
        guard major == 3, minor >= 7 else { throw VNCError.protocolError("Unsupported Screen Sharing version \(version.trimmingCharacters(in: .whitespacesAndNewlines)).") }
        let v38 = minor >= 8
        try socket.write(Array((v38 ? "RFB 003.008\n" : "RFB 003.007\n").utf8))

        // Security
        let count = Int(try socket.readU8())
        if count == 0 { throw VNCError.refused(try readReason(socket)) }
        let types = try socket.read(count)
        onEvent(.status("Signing in…"))
        if types.contains(30) {
            try socket.write([30])
            try appleAuth(socket)
        } else if types.contains(2) {
            try socket.write([2])
            try vncAuth(socket)
        } else if types.contains(1) {
            try socket.write([1])
        } else {
            throw VNCError.noSupportedSecurity(types)
        }
        if v38 || !types.contains(1) {
            let result = try socket.readU32()
            if result != 0 {
                let reason = v38 ? (try? readReason(socket)) : nil
                throw VNCError.authFailed(reason ?? "")
            }
        }

        // Init
        try socket.write([1]) // shared: don't disconnect other viewers
        let width = Int(try socket.readU16()), height = Int(try socket.readU16())
        _ = try socket.read(16) // the server's pixel format; we set our own
        let nameLength = Int(try socket.readU32())
        let name = String(decoding: try socket.read(min(nameLength, 4096)), as: UTF8.self)
        if nameLength > 4096 { _ = try socket.read(nameLength - 4096) }
        framebuffer = VNCFramebuffer(width: width, height: height)
        socket.setReadTimeout(0)
        onEvent(.connected(name: name, width: width, height: height))

        // 32-bit little-endian true color, red at bit 16: bytes B, G, R, 0 in memory.
        var pixelFormat: [UInt8] = [0, 0, 0, 0, 32, 24, 0, 1]
        pixelFormat.appendU16(255); pixelFormat.appendU16(255); pixelFormat.appendU16(255)
        pixelFormat += [16, 8, 0, 0, 0, 0]
        try socket.write(pixelFormat)
        let encodings: [Int32] = [16, 5, 1, 0, -223, -224] // ZRLE, Hextile, CopyRect, Raw, DesktopSize, LastRect
        var setEncodings: [UInt8] = [2, 0]
        setEncodings.appendU16(UInt16(encodings.count))
        for encoding in encodings { setEncodings.appendU32(UInt32(bitPattern: encoding)) }
        try socket.write(setEncodings)
        try requestUpdate(socket, incremental: false)

        while !isStopped {
            let type = try socket.readU8()
            switch type {
            case 0:
                try readFramebufferUpdate(socket)
                publish()
                lock.lock()
                let isPaused = paused
                if isPaused { updateDue = true }
                lock.unlock()
                if !isPaused { try requestUpdate(socket, incremental: true) }
            case 1: // colour map entries (unused in true color)
                _ = try socket.read(1)
                _ = try socket.readU16()
                let entries = Int(try socket.readU16())
                _ = try socket.read(entries * 6)
            case 2: // bell
                break
            case 3: // clipboard
                _ = try socket.read(3)
                let length = Int32(bitPattern: try socket.readU32())
                _ = try socket.read(Int(length.magnitude))
            default:
                throw VNCError.protocolError("Unexpected message \(type) from the Mac.")
            }
        }
    }

    private func readReason(_ socket: VNCSocket) throws -> String {
        let length = Int(try socket.readU32())
        return String(decoding: try socket.read(min(length, 4096)), as: UTF8.self)
    }

    private func requestUpdate(_ socket: VNCSocket, incremental: Bool) throws {
        lock.lock()
        requestSize = (framebuffer.width, framebuffer.height)
        lock.unlock()
        try socket.write(Self.updateRequest(incremental: incremental, width: framebuffer.width, height: framebuffer.height))
    }

    // MARK: Authentication

    /// Apple Remote Desktop authentication (security type 30).
    private func appleAuth(_ socket: VNCSocket) throws {
        let generator = try socket.readU16()
        let keyLength = Int(try socket.readU16())
        guard keyLength >= 16, keyLength <= 1024 else { throw VNCError.protocolError("Bad key length \(keyLength).") }
        let prime = try socket.read(keyLength)
        let serverPublic = try socket.read(keyLength)

        let privateKey = VNCBigNum.random(count: keyLength)
        let generatorBytes = [UInt8(generator >> 8), UInt8(generator & 0xFF)]
        let clientPublic = VNCBigNum.modPow(base: generatorBytes, exponent: privateKey, modulus: prime)
        let shared = VNCBigNum.modPow(base: serverPublic, exponent: privateKey, modulus: prime)
        let key = Array(Insecure.MD5.hash(data: Data(shared)))

        var block = VNCBigNum.random(count: 128)
        let user = Array(credentials.username.utf8.prefix(63))
        let password = Array(credentials.password.utf8.prefix(63))
        block.replaceSubrange(0..<user.count, with: user); block[user.count] = 0
        block.replaceSubrange(64..<(64 + password.count), with: password); block[64 + password.count] = 0
        let encrypted = try VNCCrypto.ecb(algorithm: CCAlgorithm(kCCAlgorithmAES128), key: key, data: block)
        try socket.write(encrypted + clientPublic)
    }

    /// Legacy VNC password (security type 2): DES of the challenge, at most 8 characters.
    private func vncAuth(_ socket: VNCSocket) throws {
        let challenge = try socket.read(16)
        var key = [UInt8](repeating: 0, count: 8)
        for (index, byte) in credentials.password.utf8.prefix(8).enumerated() {
            // The key's bits are mirrored in each byte (a quirk of the original VNC).
            var mirrored: UInt8 = 0
            for bit in 0..<8 where byte & (1 << bit) != 0 { mirrored |= 0x80 >> bit }
            key[index] = mirrored
        }
        try socket.write(try VNCCrypto.ecb(algorithm: CCAlgorithm(kCCAlgorithmDES), key: key, data: challenge))
    }

    // MARK: Framebuffer updates

    private func readFramebufferUpdate(_ socket: VNCSocket) throws {
        _ = try socket.readU8()
        let rectangles = Int(try socket.readU16())
        for _ in 0..<rectangles {
            let x = Int(try socket.readU16()), y = Int(try socket.readU16())
            let w = Int(try socket.readU16()), h = Int(try socket.readU16())
            let encoding = Int32(bitPattern: try socket.readU32())
            switch encoding {
            case 0:
                let data = try socket.read(w * h * 4)
                data.withUnsafeBufferPointer { framebuffer.blit(x: x, y: y, w: w, h: h, bytes: $0, bytesPerPixel: 4) }
            case 1:
                let sx = Int(try socket.readU16()), sy = Int(try socket.readU16())
                framebuffer.copy(fromX: sx, fromY: sy, toX: x, toY: y, w: w, h: h)
            case 5:
                try decodeHextile(socket, x: x, y: y, w: w, h: h)
            case 16:
                let length = Int(try socket.readU32())
                let data = try inflater.inflate(try socket.read(length))
                try VNCZRLE.decode(data, into: &framebuffer, x: x, y: y, w: w, h: h)
            case -223:
                framebuffer = VNCFramebuffer(width: w, height: h)
                onEvent(.connected(name: "", width: w, height: h))
            case -224:
                return
            default:
                throw VNCError.protocolError("Unsupported picture encoding \(encoding).")
            }
        }
    }

    private func decodeHextile(_ socket: VNCSocket, x: Int, y: Int, w: Int, h: Int) throws {
        var background: UInt32 = 0, foreground: UInt32 = 0
        for ty in stride(from: y, to: y + h, by: 16) {
            for tx in stride(from: x, to: x + w, by: 16) {
                let tw = min(16, x + w - tx), th = min(16, y + h - ty)
                let mask = try socket.readU8()
                if mask & 1 != 0 {
                    let data = try socket.read(tw * th * 4)
                    data.withUnsafeBufferPointer { framebuffer.blit(x: tx, y: ty, w: tw, h: th, bytes: $0, bytesPerPixel: 4) }
                    continue
                }
                if mask & 2 != 0 { background = VNCFramebuffer.pixel(try socket.read(4), 0, bytesPerPixel: 4) }
                if mask & 4 != 0 { foreground = VNCFramebuffer.pixel(try socket.read(4), 0, bytesPerPixel: 4) }
                framebuffer.fill(x: tx, y: ty, w: tw, h: th, color: background)
                guard mask & 8 != 0 else { continue }
                let subrects = Int(try socket.readU8())
                let colored = mask & 16 != 0
                for _ in 0..<subrects {
                    let color = colored ? VNCFramebuffer.pixel(try socket.read(4), 0, bytesPerPixel: 4) : foreground
                    let xy = try socket.readU8(), wh = try socket.readU8()
                    framebuffer.fill(x: tx + Int(xy >> 4), y: ty + Int(xy & 15),
                                     w: Int(wh >> 4) + 1, h: Int(wh & 15) + 1, color: color)
                }
            }
        }
    }

    /// Every update is shown, at most 20 a second (each is a full copy of the framebuffer):
    /// instead of skipping one, it waits before asking for the next.
    private func publish() {
        let wait = 0.05 - Date().timeIntervalSince(lastPublish)
        if wait > 0 { Thread.sleep(forTimeInterval: wait) }
        lastPublish = Date()
        if let image = framebuffer.makeImage() { onEvent(.frame(image)) }
    }
}

nonisolated enum VNCError: LocalizedError, Sendable {
    case connect(String)
    case closed
    case refused(String)
    case authFailed(String)
    case noSupportedSecurity([UInt8])
    case protocolError(String)

    var errorDescription: String? {
        switch self {
        case .connect(let detail):
            "Couldn't reach Screen Sharing on the Mac (\(detail)). Check that Screen Sharing is on in System Settings → General → Sharing, and that Tailscale is connected on both."
        case .closed:
            "The Mac closed the connection."
        case .refused(let reason):
            reason.isEmpty ? "The Mac refused the connection." : "The Mac refused the connection: \(reason)"
        case .authFailed(let reason):
            "The Mac didn't accept that account name and password." + (reason.isEmpty ? "" : " (\(reason))")
        case .noSupportedSecurity(let types):
            "The Mac offers no sign-in method this app supports (\(types.map(String.init).joined(separator: ", ")))."
        case .protocolError(let detail):
            detail
        }
    }

    var isAuthFailure: Bool {
        if case .authFailed = self { return true }
        return false
    }
}

// MARK: - Keysyms

nonisolated enum VNCKeysym {
    static let returnKey: UInt32 = 0xFF0D
    static let backspace: UInt32 = 0xFF08
    static let tab: UInt32 = 0xFF09
    static let escape: UInt32 = 0xFF1B
    static let delete: UInt32 = 0xFFFF
    static let left: UInt32 = 0xFF51, up: UInt32 = 0xFF52, right: UInt32 = 0xFF53, down: UInt32 = 0xFF54
    static let shift: UInt32 = 0xFFE1
    static let control: UInt32 = 0xFFE3
    /// Command: the Mac's server maps Meta/Super to ⌘.
    static let command: UInt32 = 0xFFE7
    static let option: UInt32 = 0xFFE9

    static func forCharacter(_ scalar: Unicode.Scalar) -> UInt32 {
        switch scalar.value {
        case 0x0A, 0x0D: returnKey
        case 0x09: tab
        case 0x20...0x7E, 0xA0...0xFF: scalar.value
        default: 0x0100_0000 + scalar.value
        }
    }
}

// MARK: - Framebuffer

nonisolated struct VNCFramebuffer {
    let width: Int
    let height: Int
    /// 0x00RRGGBB, which is B, G, R, 0 in memory.
    var pixels: [UInt32]

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        pixels = [UInt32](repeating: 0, count: max(0, width * height))
    }

    @inline(__always)
    static func pixel<C: RandomAccessCollection>(_ bytes: C, _ offset: Int, bytesPerPixel: Int) -> UInt32 where C.Element == UInt8, C.Index == Int {
        let base = bytes.startIndex + offset
        return UInt32(bytes[base]) | UInt32(bytes[base + 1]) << 8 | UInt32(bytes[base + 2]) << 16
    }

    mutating func fill(x: Int, y: Int, w: Int, h: Int, color: UInt32) {
        let x0 = max(0, x), y0 = max(0, y), x1 = min(width, x + w), y1 = min(height, y + h)
        guard x0 < x1, y0 < y1 else { return }
        pixels.withUnsafeMutableBufferPointer { buffer in
            for row in y0..<y1 {
                let start = row * width
                for column in x0..<x1 { buffer[start + column] = color }
            }
        }
    }

    mutating func blit(x: Int, y: Int, w: Int, h: Int, bytes: UnsafeBufferPointer<UInt8>, bytesPerPixel: Int) {
        guard bytes.count >= w * h * bytesPerPixel else { return }
        let width = self.width, height = self.height
        pixels.withUnsafeMutableBufferPointer { buffer in
            for row in 0..<h where y + row >= 0 && y + row < height {
                for column in 0..<w where x + column >= 0 && x + column < width {
                    let offset = (row * w + column) * bytesPerPixel
                    buffer[(y + row) * width + x + column] =
                        UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16
                }
            }
        }
    }

    mutating func copy(fromX: Int, fromY: Int, toX: Int, toY: Int, w: Int, h: Int) {
        guard fromX >= 0, fromY >= 0, toX >= 0, toY >= 0,
              fromX + w <= width, toX + w <= width, fromY + h <= height, toY + h <= height else { return }
        // Rows in the order that never overwrites a row before it's copied.
        let rows: [Int] = toY > fromY ? Array((0..<h).reversed()) : Array(0..<h)
        let width = self.width
        pixels.withUnsafeMutableBufferPointer { buffer in
            let base = buffer.baseAddress!
            for row in rows {
                memmove(base + (toY + row) * width + toX, base + (fromY + row) * width + fromX, w * 4)
            }
        }
    }

    func makeImage() -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        let data = pixels.withUnsafeBufferPointer { Data(buffer: $0) }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

// MARK: - ZRLE

nonisolated enum VNCZRLE {
    /// Decodes one rectangle's inflated ZRLE data. Pixels are 3-byte CPIXELs (B, G, R).
    static func decode(_ data: [UInt8], into framebuffer: inout VNCFramebuffer, x: Int, y: Int, w: Int, h: Int) throws {
        var position = 0
        func byte() throws -> UInt8 {
            guard position < data.count else { throw VNCError.protocolError("Truncated ZRLE data.") }
            defer { position += 1 }
            return data[position]
        }
        func cpixel() throws -> UInt32 {
            guard position + 3 <= data.count else { throw VNCError.protocolError("Truncated ZRLE data.") }
            defer { position += 3 }
            return UInt32(data[position]) | UInt32(data[position + 1]) << 8 | UInt32(data[position + 2]) << 16
        }
        func runLength() throws -> Int {
            var length = 1
            while true {
                let next = try byte()
                length += Int(next)
                if next != 255 { return length }
            }
        }

        var tile = [UInt32](repeating: 0, count: 64 * 64)
        for ty in stride(from: y, to: y + h, by: 64) {
            for tx in stride(from: x, to: x + w, by: 64) {
                let tw = min(64, x + w - tx), th = min(64, y + h - ty), count = tw * th
                let subencoding = try byte()
                switch subencoding {
                case 0:
                    for index in 0..<count { tile[index] = try cpixel() }
                case 1:
                    framebuffer.fill(x: tx, y: ty, w: tw, h: th, color: try cpixel())
                    continue
                case 2...16:
                    let size = Int(subencoding)
                    var palette = [UInt32]()
                    for _ in 0..<size { palette.append(try cpixel()) }
                    let bits = size == 2 ? 1 : size <= 4 ? 2 : 4
                    let mask = UInt8((1 << bits) - 1)
                    for row in 0..<th {
                        var current: UInt8 = 0, left = 0
                        for column in 0..<tw {
                            if left == 0 { current = try byte(); left = 8 }
                            left -= bits
                            let index = Int((current >> UInt8(left)) & mask)
                            tile[row * tw + column] = index < size ? palette[index] : 0
                        }
                    }
                case 128:
                    var index = 0
                    while index < count {
                        let color = try cpixel()
                        let run = min(try runLength(), count - index)
                        for offset in 0..<run { tile[index + offset] = color }
                        index += run
                    }
                case 130...255:
                    let size = Int(subencoding) - 128
                    var palette = [UInt32]()
                    for _ in 0..<size { palette.append(try cpixel()) }
                    var index = 0
                    while index < count {
                        let value = try byte()
                        let color = Int(value & 0x7F) < size ? palette[Int(value & 0x7F)] : 0
                        let run = value & 0x80 != 0 ? min(try runLength(), count - index) : 1
                        for offset in 0..<run { tile[index + offset] = color }
                        index += run
                    }
                default:
                    throw VNCError.protocolError("Bad ZRLE tile type \(subencoding).")
                }
                for row in 0..<th {
                    let targetY = ty + row
                    guard targetY < framebuffer.height else { break }
                    for column in 0..<tw where tx + column < framebuffer.width {
                        framebuffer.pixels[targetY * framebuffer.width + tx + column] = tile[row * tw + column]
                    }
                }
            }
        }
    }
}

/// One zlib stream for the whole connection, as ZRLE requires. This uses zlib itself: Apple's
/// Compression framework holds back part of its output until more input arrives, so a large
/// update (the desktop appearing after unlocking) came out short and failed to decode.
nonisolated final class VNCInflater {
    // Allocated once so its address never changes: zlib checks that it's the stream it set up.
    private let stream = UnsafeMutablePointer<z_stream>.allocate(capacity: 1)
    private var started = false
    private let chunk = 256 * 1024
    private let output: UnsafeMutablePointer<UInt8>

    init() {
        stream.initialize(to: z_stream())
        output = .allocate(capacity: chunk)
    }

    deinit {
        if started { inflateEnd(stream) }
        stream.deinitialize(count: 1)
        stream.deallocate()
        output.deallocate()
    }

    func inflate(_ input: [UInt8]) throws -> [UInt8] {
        if !started {
            guard inflateInit_(stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                throw VNCError.protocolError("Couldn't start decompression.")
            }
            started = true
        }
        var result = [UInt8]()
        result.reserveCapacity(input.count * 4)
        var input = input
        try input.withUnsafeMutableBufferPointer { buffer in
            stream.pointee.next_in = buffer.baseAddress
            stream.pointee.avail_in = uInt(buffer.count)
            defer { stream.pointee.next_in = nil; stream.pointee.avail_in = 0 }
            repeat {
                stream.pointee.next_out = output
                stream.pointee.avail_out = uInt(chunk)
                let status = zlib.inflate(stream, Z_SYNC_FLUSH)
                // Z_BUF_ERROR only means there was nothing more to do with this input.
                guard status == Z_OK || status == Z_BUF_ERROR || status == Z_STREAM_END else {
                    throw VNCError.protocolError("Corrupt compressed picture data.")
                }
                result.append(contentsOf: UnsafeBufferPointer(start: output, count: chunk - Int(stream.pointee.avail_out)))
                if status != Z_OK { break }
            } while stream.pointee.avail_in > 0 || stream.pointee.avail_out == 0
        }
        return result
    }
}

// MARK: - Crypto helpers

nonisolated enum VNCCrypto {
    static func ecb(algorithm: CCAlgorithm, key: [UInt8], data: [UInt8]) throws -> [UInt8] {
        var output = [UInt8](repeating: 0, count: data.count + 16)
        var moved = 0
        let status = CCCrypt(CCOperation(kCCEncrypt), algorithm, CCOptions(kCCOptionECBMode),
                             key, key.count, nil, data, data.count, &output, output.count, &moved)
        guard status == kCCSuccess else { throw VNCError.protocolError("Encryption failed (\(status)).") }
        return Array(output.prefix(moved))
    }
}

/// Just enough big-number arithmetic for Diffie-Hellman: modular exponentiation with
/// Montgomery multiplication over 32-bit limbs. Numbers are big-endian byte arrays.
nonisolated enum VNCBigNum {
    static func random(count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return bytes
    }

    /// base^exponent mod modulus (odd), as many bytes as the modulus.
    static func modPow(base: [UInt8], exponent: [UInt8], modulus: [UInt8]) -> [UInt8] {
        let n = (modulus.count + 3) / 4
        let m = limbs(modulus, n)
        var x = limbs(base, n)
        if compare(x, m) >= 0 { x = subtract(x, m) } // base < modulus in practice
        var inverse: UInt32 = 1
        for _ in 0..<5 { inverse = inverse &* (2 &- m[0] &* inverse) }
        let n0 = 0 &- inverse

        // R^2 mod m, R = 2^(32n), by doubling 1 that many times.
        var r2 = [UInt32](repeating: 0, count: n)
        r2[0] = 1
        for _ in 0..<(64 * n) {
            var carry: UInt32 = 0
            for index in 0..<n {
                let next = r2[index] >> 31
                r2[index] = r2[index] << 1 | carry
                carry = next
            }
            if carry != 0 || compare(r2, m) >= 0 { r2 = subtract(r2, m) }
        }

        let montBase = montMul(x, r2, m, n0)
        var one = [UInt32](repeating: 0, count: n); one[0] = 1
        var result = montMul(one, r2, m, n0)
        for byte in exponent {
            for bit in (0..<8).reversed() {
                result = montMul(result, result, m, n0)
                if byte & (1 << bit) != 0 { result = montMul(result, montBase, m, n0) }
            }
        }
        result = montMul(result, one, m, n0)
        return bytes(result, modulus.count)
    }

    private static func limbs(_ bytes: [UInt8], _ n: Int) -> [UInt32] {
        var result = [UInt32](repeating: 0, count: n)
        for (index, byte) in bytes.reversed().enumerated() where index / 4 < n {
            result[index / 4] |= UInt32(byte) << (8 * UInt32(index % 4))
        }
        return result
    }

    private static func bytes(_ limbs: [UInt32], _ count: Int) -> [UInt8] {
        var result = [UInt8](repeating: 0, count: count)
        for index in 0..<count {
            let limb = index / 4
            guard limb < limbs.count else { break }
            result[count - 1 - index] = UInt8((limbs[limb] >> (8 * UInt32(index % 4))) & 0xFF)
        }
        return result
    }

    private static func compare(_ a: [UInt32], _ b: [UInt32]) -> Int {
        for index in (0..<a.count).reversed() where a[index] != b[index] {
            return a[index] < b[index] ? -1 : 1
        }
        return 0
    }

    private static func subtract(_ a: [UInt32], _ b: [UInt32]) -> [UInt32] {
        var result = a
        var borrow: Int64 = 0
        for index in 0..<a.count {
            var difference = Int64(a[index]) - Int64(b[index]) - borrow
            borrow = difference < 0 ? 1 : 0
            if difference < 0 { difference += 1 << 32 }
            result[index] = UInt32(difference)
        }
        return result
    }

    private static func montMul(_ a: [UInt32], _ b: [UInt32], _ m: [UInt32], _ n0: UInt32) -> [UInt32] {
        let n = m.count
        var t = [UInt32](repeating: 0, count: n + 2)
        for i in 0..<n {
            var carry: UInt64 = 0
            let bi = UInt64(b[i])
            for j in 0..<n {
                let sum = UInt64(t[j]) + UInt64(a[j]) * bi + carry
                t[j] = UInt32(truncatingIfNeeded: sum)
                carry = sum >> 32
            }
            var sum = UInt64(t[n]) + carry
            t[n] = UInt32(truncatingIfNeeded: sum)
            t[n + 1] = UInt32(sum >> 32)

            let q = UInt64(t[0] &* n0)
            sum = UInt64(t[0]) + q * UInt64(m[0])
            carry = sum >> 32
            for j in 1..<n {
                sum = UInt64(t[j]) + q * UInt64(m[j]) + carry
                t[j - 1] = UInt32(truncatingIfNeeded: sum)
                carry = sum >> 32
            }
            sum = UInt64(t[n]) + carry
            t[n - 1] = UInt32(truncatingIfNeeded: sum)
            t[n] = t[n + 1] &+ UInt32(sum >> 32)
        }
        var result = Array(t[0..<n])
        if t[n] != 0 || compare(result, m) >= 0 { result = subtract(result, m) }
        return result
    }
}

// MARK: - Socket

/// A blocking TCP socket with a read buffer, used from the client's thread. Writes may come
/// from any thread; close() from another thread ends a blocked read.
nonisolated final class VNCSocket: @unchecked Sendable {
    private var fd: Int32 = -1
    private let writeLock = NSLock()
    private var buffer = [UInt8]()
    private var position = 0
    private var scratch = [UInt8](repeating: 0, count: 256 * 1024)

    init(host: String, port: UInt16, timeout: TimeInterval) throws {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var list: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &list)
        guard status == 0, let first = list else {
            throw VNCError.connect("can't find \(host): \(String(cString: gai_strerror(status)))")
        }
        defer { freeaddrinfo(first) }
        var lastError = "no address"
        var entry: UnsafeMutablePointer<addrinfo>? = first
        while let info = entry {
            let candidate = Darwin.socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if candidate >= 0 {
                if let error = Self.connect(candidate, info.pointee.ai_addr, info.pointee.ai_addrlen, timeout: timeout) {
                    lastError = error
                    Darwin.close(candidate)
                } else {
                    fd = candidate
                    break
                }
            }
            entry = info.pointee.ai_next
        }
        guard fd >= 0 else { throw VNCError.connect(lastError) }
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        // The server says nothing while the screen doesn't change, so a connection lost in a
        // switch between Wi-Fi and mobile data would otherwise look like a still picture
        // forever. Keepalive probes find it within about 20 seconds.
        var idle: Int32 = 10, interval: Int32 = 3, probes: Int32 = 3
        setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPALIVE, &idle, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &interval, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &probes, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Returns an error description, or nil when connected.
    private static func connect(_ fd: Int32, _ address: UnsafeMutablePointer<sockaddr>?, _ length: socklen_t, timeout: TimeInterval) -> String? {
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        defer { _ = fcntl(fd, F_SETFL, flags) }
        if Darwin.connect(fd, address, length) == 0 { return nil }
        guard errno == EINPROGRESS else { return String(cString: strerror(errno)) }
        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let ready = poll(&descriptor, 1, Int32(timeout * 1000))
        if ready == 0 { return "timed out" }
        if ready < 0 { return String(cString: strerror(errno)) }
        var error: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size)
        return error == 0 ? nil : String(cString: strerror(error))
    }

    /// 0 for no timeout.
    func setReadTimeout(_ seconds: TimeInterval) {
        var value = timeval(tv_sec: Int(seconds), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
    }

    func close() {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard fd >= 0 else { return }
        shutdown(fd, SHUT_RDWR)
    }

    deinit {
        if fd >= 0 { Darwin.close(fd) }
    }

    func write(_ bytes: [UInt8]) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        var sent = 0
        try bytes.withUnsafeBytes { raw in
            while sent < bytes.count {
                let result = Darwin.send(fd, raw.baseAddress! + sent, bytes.count - sent, 0)
                if result < 0 {
                    if errno == EINTR { continue }
                    throw VNCError.closed
                }
                sent += result
            }
        }
    }

    private func fill(_ needed: Int) throws {
        while buffer.count - position < needed {
            if position > 0 && position >= buffer.count / 2 {
                buffer.removeFirst(position)
                position = 0
            }
            let result = scratch.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress!, $0.count, 0) }
            if result < 0 && errno == EINTR { continue }
            if result < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                throw VNCError.protocolError("The Mac stopped answering.")
            }
            guard result > 0 else { throw VNCError.closed }
            buffer.append(contentsOf: scratch[0..<result])
        }
    }

    func read(_ count: Int) throws -> [UInt8] {
        guard count > 0 else { return [] }
        try fill(count)
        defer { position += count }
        return Array(buffer[position..<(position + count)])
    }

    func readU8() throws -> UInt8 {
        try fill(1)
        defer { position += 1 }
        return buffer[position]
    }

    func readU16() throws -> UInt16 {
        try fill(2)
        defer { position += 2 }
        return UInt16(buffer[position]) << 8 | UInt16(buffer[position + 1])
    }

    func readU32() throws -> UInt32 {
        try fill(4)
        defer { position += 4 }
        return UInt32(buffer[position]) << 24 | UInt32(buffer[position + 1]) << 16
            | UInt32(buffer[position + 2]) << 8 | UInt32(buffer[position + 3])
    }
}

nonisolated extension Array where Element == UInt8 {
    mutating func appendU16(_ value: UInt16) {
        append(UInt8(value >> 8)); append(UInt8(value & 0xFF))
    }

    mutating func appendU32(_ value: UInt32) {
        append(UInt8(value >> 24)); append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 8) & 0xFF)); append(UInt8(value & 0xFF))
    }
}
