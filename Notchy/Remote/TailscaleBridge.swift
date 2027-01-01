import Foundation

/// Talks to Tailscale through its command line tool: status, identity, and the
/// `tailscale serve` entry that publishes Notchy's loopback server on the tailnet.
@Observable
final class TailscaleBridge {
    static let shared = TailscaleBridge()

    struct Status: Equatable {
        var backendState: String
        /// `mac.tail1234.ts.net`, without the trailing dot.
        var dnsName: String?
        var ownerLogin: String?
        var keyExpiry: Date?
        /// Non-empty when HTTPS certificates are enabled for the tailnet.
        var certDomains: [String]
        var online: Bool
        var tailscaleIPs: [String]

        var isRunning: Bool { backendState == "Running" }
        var httpsEnabled: Bool { !certDomains.isEmpty }
    }

    private(set) var status: Status?
    private(set) var lastError: String?
    @ObservationIgnored private var refreshing = false

    /// The app's own binary first: the others are in folders other accounts may be able to write.
    static let cliCandidates = [
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        "/usr/local/bin/tailscale",
        "/opt/homebrew/bin/tailscale",
    ]

    var cliPath: String? {
        Self.cliCandidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    struct CommandResult {
        var status: Int32
        var output: String
        var error: String
        var combined: String { (output + "\n" + error).trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// The environment for child processes. The Tailscale app's binary is both the app and
    /// its CLI, and only acts as the CLI when TERM is set; without it, it tries to start the
    /// app and fails ("The Tailscale GUI failed to start"). Notchy launched from Finder or at
    /// login has no TERM, unlike a Notchy started from a terminal.
    nonisolated static var childEnvironment: [String: String] {
        var environment = ProcessInfo.processInfo.environment
        if environment["TERM"]?.isEmpty != false { environment["TERM"] = "dumb" }
        return environment
    }

    /// Runs a command off the main thread with a timeout and returns on the main actor.
    nonisolated static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = 15) async -> CommandResult {
        await withCheckedContinuation { (continuation: CheckedContinuation<CommandResult, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                process.environment = childEnvironment
                let out = Pipe(), err = Pipe()
                process.standardOutput = out
                process.standardError = err
                process.standardInput = FileHandle.nullDevice
                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: CommandResult(status: -1, output: "", error: error.localizedDescription))
                    return
                }
                let deadline = DispatchTime.now() + timeout
                let group = DispatchGroup()
                var outData = Data(), errData = Data()
                group.enter()
                DispatchQueue.global().async { outData = out.fileHandleForReading.readDataToEndOfFile(); group.leave() }
                group.enter()
                DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
                if group.wait(timeout: deadline) == .timedOut {
                    process.terminate()
                    _ = group.wait(timeout: .now() + 2)
                }
                process.waitUntilExit()
                continuation.resume(returning: CommandResult(
                    status: process.terminationStatus,
                    output: String(data: outData, encoding: .utf8) ?? "",
                    error: String(data: errData, encoding: .utf8) ?? ""
                ))
            }
        }
    }

    func tailscale(_ arguments: [String], timeout: TimeInterval = 15) async -> CommandResult {
        guard let cli = cliPath else {
            return CommandResult(status: -1, output: "", error: "Tailscale's command line tool wasn't found.")
        }
        return await Self.run(cli, arguments, timeout: timeout)
    }

    @discardableResult
    func refresh() async -> Status? {
        guard !refreshing else { return status }
        refreshing = true
        defer { refreshing = false }
        let result = await tailscale(["status", "--json"])
        guard result.status == 0, let data = result.output.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            lastError = result.combined.isEmpty ? "Tailscale isn't running." : result.combined
            status = nil
            return nil
        }
        lastError = nil
        let me = json["Self"] as? [String: Any] ?? [:]
        var dns = me["DNSName"] as? String
        if dns?.hasSuffix(".") == true { dns?.removeLast() }
        var login: String?
        if let userId = me["UserID"].map({ "\($0)" }),
           let users = json["User"] as? [String: Any],
           let user = users[userId] as? [String: Any] {
            login = user["LoginName"] as? String
        }
        var expiry: Date?
        if let text = me["KeyExpiry"] as? String {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            expiry = formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text)
        }
        let newStatus = Status(
            backendState: json["BackendState"] as? String ?? "Unknown",
            dnsName: dns,
            ownerLogin: login,
            keyExpiry: expiry,
            certDomains: json["CertDomains"] as? [String] ?? [],
            online: me["Online"] as? Bool ?? false,
            tailscaleIPs: me["TailscaleIPs"] as? [String] ?? []
        )
        if newStatus != status { status = newStatus }
        return newStatus
    }

    // MARK: - serve

    enum ServeResult {
        case ok
        /// Tailscale wants the user to enable Serve (or HTTPS) in the admin console first.
        case needsApproval(url: String, message: String)
        case failed(String)
    }

    func enableServe(httpsPort: Int, localPort: UInt16) async -> ServeResult {
        let result = await tailscale(["serve", "--bg", "--yes", "--https=\(httpsPort)", "http://127.0.0.1:\(localPort)"], timeout: 30)
        if result.status == 0 { return .ok }
        let text = result.combined
        if let url = Self.firstURL(in: text) { return .needsApproval(url: url, message: text) }
        return .failed(text.isEmpty ? "tailscale serve failed (\(result.status))" : text)
    }

    func disableServe(httpsPort: Int) async {
        _ = await tailscale(["serve", "--https=\(httpsPort)", "off"], timeout: 15)
    }

    /// For quitting: removes the serve entry before returning (at most `timeout`), so the
    /// address doesn't keep forwarding to a local port anyone could then open.
    func disableServeNow(httpsPort: Int, timeout: TimeInterval = 4) {
        guard let cli = cliPath else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: cli)
        process.arguments = ["serve", "--https=\(httpsPort)", "off"]
        process.environment = Self.childEnvironment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return }
        if done.wait(timeout: .now() + timeout) == .timedOut { process.terminate() }
    }

    /// The local target `tailscale serve` forwards this HTTPS port to, if any.
    func serveTarget(httpsPort: Int) async -> String? {
        let result = await tailscale(["serve", "status", "--json"])
        guard result.status == 0, let data = result.output.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let web = json["Web"] as? [String: Any] else { return nil }
        for (hostPort, value) in web where hostPort.hasSuffix(":\(httpsPort)") {
            if let handlers = (value as? [String: Any])?["Handlers"] as? [String: Any],
               let root = handlers["/"] as? [String: Any],
               let proxy = root["Proxy"] as? String {
                return proxy
            }
        }
        return nil
    }

    static func firstURL(in text: String) -> String? {
        guard let range = text.range(of: #"https://[^\s]+"#, options: .regularExpression) else { return nil }
        return String(text[range])
    }
}
