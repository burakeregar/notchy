import Foundation
import AppKit
import CoreImage

/// A Unix socket (mode 0600, in Application Support) for the `notchy` command line
/// tool, so remote access can be repaired over SSH: `notchy pair`, `notchy remote on`.
/// One line in, a text answer out, then the connection closes.
final class ControlSocket {
    static let shared = ControlSocket()

    static var path: String {
        RemoteAccess.supportDirectory.appendingPathComponent("control.sock").path
    }

    private var listenFD: Int32 = -1
    private var source: DispatchSourceRead?

    func start() {
        guard listenFD < 0 else { return }
        let path = Self.path
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let maxLength = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < maxLength else {
            close(fd)
            Log.warning("Control socket path too long", category: "remote")
            return
        }
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: maxLength) { chars in
                _ = path.withCString { strncpy(chars, $0, maxLength - 1) }
            }
        }
        let previousMask = umask(0o077)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        umask(previousMask)
        guard bound == 0, listen(fd, 4) == 0 else {
            Log.warning("Control socket bind failed: \(String(cString: strerror(errno)))", category: "remote")
            close(fd)
            return
        }
        chmod(path, 0o600)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.acceptClient() }
        }
        source.resume()
        self.source = source
    }

    func stop() {
        source?.cancel()
        source = nil
        if listenFD >= 0 { close(listenFD) }
        listenFD = -1
        unlink(Self.path)
    }

    private func acceptClient() {
        let client = accept(listenFD, nil, nil)
        guard client >= 0 else { return }
        // Only the same user may talk to Notchy, even if the file mode were changed.
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else {
            close(client)
            return
        }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while data.count < 4096 {
            let count = read(client, &buffer, buffer.count)
            if count <= 0 { break }
            data.append(contentsOf: buffer[0..<count])
            if data.contains(0x0a) { break }
        }
        let line = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let reply = { (text: String) in
            let bytes = Array((text.hasSuffix("\n") ? text : text + "\n").utf8)
            var offset = 0
            while offset < bytes.count {
                let written = bytes[offset...].withUnsafeBufferPointer { write(client, $0.baseAddress, $0.count) }
                if written <= 0 { break }
                offset += written
            }
            close(client)
        }
        handle(line, reply: reply)
    }

    private func handle(_ line: String, reply: @escaping (String) -> Void) {
        let words = line.split(separator: " ").map(String.init)
        let access = RemoteAccess.shared
        switch words.first ?? "help" {
        case "pair":
            guard access.isEnabled else {
                reply("Remote access is off. Turn it on first: notchy remote on")
                return
            }
            let viewOnly = words.dropFirst().contains("view")
            let code = access.createPairingCode(scope: viewOnly ? "view" : "full")
            var text = "Pairing code: \(RemoteProtocol.formatPairingCode(code))  (valid 5 minutes, single use\(viewOnly ? ", view only" : ""))\n"
            if let url = access.pairingURL {
                text += "Open on the phone: \(url)\n"
                if let qr = QRCode.text(for: url) { text += "\n" + qr }
            } else {
                text += "The tailnet address isn't known yet (is Tailscale running?).\n"
            }
            reply(text)
        case "status":
            reply(statusText())
        case "remote":
            guard words.count > 1, ["on", "off"].contains(words[1]) else {
                reply("Usage: notchy remote on|off")
                return
            }
            Task {
                await access.setEnabled(words[1] == "on")
                try? await Task.sleep(nanoseconds: 300_000_000)
                reply(self.statusText())
            }
        case "ready":
            guard words.count > 1, ["on", "off"].contains(words[1]) else {
                reply("Usage: notchy ready on|off")
                return
            }
            RemoteReady.shared.setOn(words[1] == "on")
            reply("Remote Ready \(words[1]).")
        case "devices":
            let devices = access.server.devices.devices
            if devices.isEmpty {
                reply("No paired devices.")
            } else {
                let formatter = RelativeDateTimeFormatter()
                reply(devices.map { device in
                    let seen = device.lastSeenAt.map { formatter.localizedString(for: $0, relativeTo: Date()) } ?? "never"
                    return "\(device.id.prefix(8))  \(device.name)  (\(device.platform), \(device.scope), last seen \(seen))"
                }.joined(separator: "\n"))
            }
        case "revoke":
            guard words.count > 1, words[1].count >= 4 else {
                reply("Usage: notchy revoke <id prefix from `notchy devices`>")
                return
            }
            let matches = access.server.devices.devices.filter { $0.id.hasPrefix(words[1].lowercased()) }
            guard matches.count == 1, let device = matches.first else {
                reply(matches.isEmpty ? "No device with that id." : "More than one device matches; use more characters.")
                return
            }
            access.revoke(device)
            reply("Revoked \(device.name).")
        default:
            reply("""
            notchy pair [view]     create a pairing code (and QR code) for a phone or browser;
                                   "view" pairs a device that can watch but not type
            notchy status          remote access, Tailscale, Remote Ready and connections
            notchy remote on|off   turn remote access on or off
            notchy ready on|off    turn Remote Ready on or off
            notchy devices         list paired devices
            notchy revoke <id>     remove a paired device
            """)
        }
    }

    private func statusText() -> String {
        let access = RemoteAccess.shared
        let ready = RemoteReady.shared
        var lines: [String] = []
        switch access.phase {
        case .off: lines.append("Remote access: off")
        case .starting: lines.append("Remote access: starting")
        case .running: lines.append("Remote access: on at \(access.publicURL ?? "?")")
        case .needsApproval(let url, _): lines.append("Remote access: waiting for approval in Tailscale: \(url)")
        case .failed(let message): lines.append("Remote access: failed: \(message)")
        }
        if let status = access.tailscale.status {
            lines.append("Tailscale: \(status.backendState), \(status.dnsName ?? "no name"), HTTPS certificates \(status.httpsEnabled ? "on" : "off"), key expiry \(status.keyExpiry.map { "on (\($0.formatted(date: .abbreviated, time: .omitted)))" } ?? "off")")
        } else {
            lines.append("Tailscale: \(access.tailscale.lastError ?? "unknown")")
        }
        var readyLine = "Remote Ready: \(ready.isOn ? "on" : "off")"
        if ready.isOn { readyLine += ", lid-closed mode \(ready.lidClosedModeActive ? "active" : "inactive")" }
        if let percent = ready.power.batteryPercent { readyLine += ", battery \(percent) %" }
        if let ac = ready.power.onAC { readyLine += ac ? ", on charger" : ", on battery" }
        lines.append(readyLine)
        let clients = access.server.readyClients.compactMap { $0.device?.name }
        lines.append("Connected: \(clients.isEmpty ? "nobody" : clients.joined(separator: ", "))")
        lines.append("Paired devices: \(access.server.devices.devices.count)")
        return lines.joined(separator: "\n")
    }
}

enum QRCode {
    /// The modules of a QR code, true = dark.
    static func matrix(for text: String) -> [[Bool]]? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let image = filter.outputImage else { return nil }
        let context = CIContext(options: [.useSoftwareRenderer: true])
        guard let cg = context.createCGImage(image, from: image.extent) else { return nil }
        let width = cg.width, height = cg.height
        var pixels = [UInt8](repeating: 0, count: width * height)
        guard let gray = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                   space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        gray.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        return (0..<height).map { y in (0..<width).map { x in pixels[y * width + x] < 128 } }
    }

    /// Half-block rendering for a terminal: light modules are drawn, so it scans on a
    /// dark background, with a quiet zone around it.
    static func text(for string: String) -> String? {
        guard var rows = matrix(for: string) else { return nil }
        let quiet = 2
        let width = (rows.first?.count ?? 0) + quiet * 2
        rows = rows.map { Array(repeating: false, count: quiet) + $0 + Array(repeating: false, count: quiet) }
        rows = Array(repeating: Array(repeating: false, count: width), count: quiet) + rows + Array(repeating: Array(repeating: false, count: width), count: quiet)
        if rows.count % 2 == 1 { rows.append(Array(repeating: false, count: width)) }
        var out = ""
        for y in stride(from: 0, to: rows.count, by: 2) {
            for x in 0..<width {
                let top = !rows[y][x], bottom = !rows[y + 1][x] // light = drawn
                switch (top, bottom) {
                case (true, true): out += "█"
                case (true, false): out += "▀"
                case (false, true): out += "▄"
                case (false, false): out += " "
                }
            }
            out += "\n"
        }
        return out
    }

    static func image(for string: String, size: CGFloat) -> NSImage? {
        guard let matrix = matrix(for: string), !matrix.isEmpty else { return nil }
        let count = matrix.count + 4
        let image = NSImage(size: NSSize(width: size, height: size))
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: size, height: size).fill()
        NSColor.black.setFill()
        let module = size / CGFloat(count)
        for (y, row) in matrix.enumerated() {
            for (x, dark) in row.enumerated() where dark {
                NSRect(x: CGFloat(x + 2) * module, y: size - CGFloat(y + 3) * module, width: module, height: module).fill()
            }
        }
        image.unlockFocus()
        return image
    }
}
