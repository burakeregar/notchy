import AppKit
import Network
import ServiceManagement

/// The "Check before leaving" list: everything that could silently lock you out.
/// Notchy only reads these settings; each row says why it matters and opens the right place.
@Observable
final class RemoteSetupChecks {
    static let shared = RemoteSetupChecks()

    enum State: Equatable { case ok, warning, problem, unknown }

    struct Check: Identifiable, Equatable {
        let id: String
        var title: String
        var state: State
        var detail: String
        var actionTitle: String?
        var actionURL: String?
    }

    private(set) var checks: [Check] = []
    private(set) var isRunning = false
    private(set) var lastRun: Date?

    var summary: String {
        guard !checks.isEmpty else { return "Not checked yet" }
        let problems = checks.filter { $0.state == .problem }.count
        let warnings = checks.filter { $0.state == .warning }.count
        if problems == 0 && warnings == 0 { return "Ready to leave" }
        var parts: [String] = []
        if problems > 0 { parts.append("\(problems) problem\(problems == 1 ? "" : "s")") }
        if warnings > 0 { parts.append("\(warnings) warning\(warnings == 1 ? "" : "s")") }
        return parts.joined(separator: ", ")
    }

    func run() async {
        guard !isRunning else { return }
        isRunning = true
        defer { isRunning = false; lastRun = Date() }
        let access = RemoteAccess.shared
        let ready = RemoteReady.shared
        let status = await access.tailscale.refresh()
        ready.refreshPower()
        await ready.refreshHelperInstalled()
        var list: [Check] = []

        // Tailscale
        if let status, status.isRunning {
            list.append(Check(id: "tailscale", title: "Tailscale is connected", state: .ok,
                              detail: "\(status.dnsName ?? "This Mac") as \(status.ownerLogin ?? "?")."))
        } else {
            list.append(Check(id: "tailscale", title: "Tailscale isn't connected", state: .problem,
                              detail: access.tailscale.lastError ?? "Open Tailscale and sign in.",
                              actionTitle: "Open Tailscale", actionURL: "file:///Applications/Tailscale.app"))
        }
        if let status {
            if let expiry = status.keyExpiry {
                let days = Int(expiry.timeIntervalSinceNow / 86400)
                list.append(Check(id: "keyexpiry", title: "Tailscale key expires in \(max(days, 0)) days", state: days < 14 ? .problem : .warning,
                                  detail: "When it expires the Mac drops off your tailnet until you sign in again at the Mac. Disable key expiry for this machine in the admin console.",
                                  actionTitle: "Open admin console", actionURL: "https://login.tailscale.com/admin/machines"))
            } else {
                list.append(Check(id: "keyexpiry", title: "Tailscale key expiry is off", state: .ok,
                                  detail: "The Mac won't be signed out of the tailnet after 180 days."))
            }
            list.append(status.httpsEnabled
                ? Check(id: "https", title: "HTTPS certificates are on", state: .ok, detail: "Needed for the secure address your phone uses.")
                : Check(id: "https", title: "HTTPS certificates are off", state: .problem,
                        detail: "Turn on MagicDNS and HTTPS Certificates in the DNS page of the admin console. Note: the Mac's tailnet name then appears in public certificate logs.",
                        actionTitle: "Open DNS settings", actionURL: "https://login.tailscale.com/admin/dns"))
        }

        // Remote access itself
        switch access.phase {
        case .running:
            let devices = access.server.devices.devices
            list.append(Check(id: "remote", title: "Remote access is on", state: .ok, detail: access.publicURL ?? ""))
            let hasApp = devices.contains { $0.platform == "ios" }
            let hasWeb = devices.contains { $0.platform == "web" }
            if devices.isEmpty {
                list.append(Check(id: "devices", title: "No device is paired", state: .problem,
                                  detail: "Pair your iPhone (the app or Safari) before you leave."))
            } else if !(hasApp && hasWeb) {
                list.append(Check(id: "devices", title: "Only one way in is paired", state: .warning,
                                  detail: hasApp ? "Pair Safari too: it still works if the app's build expires." : "Pair the iPhone app too: better keyboard, Face ID."))
            } else {
                list.append(Check(id: "devices", title: "App and Safari are paired", state: .ok, detail: "\(devices.count) device\(devices.count == 1 ? "" : "s")."))
            }
        case .needsApproval(let url, _):
            list.append(Check(id: "remote", title: "Tailscale needs your approval", state: .problem,
                              detail: "Tailscale Serve isn't enabled for this tailnet yet.", actionTitle: "Approve", actionURL: url))
        case .failed(let message):
            list.append(Check(id: "remote", title: "Remote access failed", state: .problem, detail: message))
        case .off, .starting:
            list.append(Check(id: "remote", title: "Remote access is off", state: .problem, detail: "Turn it on above."))
        }

        // Fallbacks
        let ssh = await Self.portOpen(22)
        list.append(ssh
            ? Check(id: "ssh", title: "Remote Login (SSH) is on", state: .ok, detail: "Fallback if Notchy itself stops: `notchy pair` and `open /Applications/Notchy.app` work over SSH.")
            : Check(id: "ssh", title: "Remote Login (SSH) is off", state: .warning,
                    detail: "Turn it on for a way in that doesn't depend on Notchy (use an SSH key from your phone).",
                    actionTitle: "Open Sharing settings", actionURL: "x-apple.systempreferences:com.apple.Sharing-Settings.extension"))
        let vnc = await Self.portOpen(5900)
        list.append(vnc
            ? Check(id: "screensharing", title: "Screen Sharing is on", state: .ok, detail: "The iPhone app can unlock the Mac with it (Unlock Mac), even when Notchy isn't running.")
            : Check(id: "screensharing", title: "Screen Sharing is off", state: .warning,
                    detail: "Turn it on so the iPhone app can unlock the Mac: its keyboard works on the lock screen, unlike Notchy's screen sharing. Under \"Allow access for\", only your account.",
                    actionTitle: "Open Sharing settings", actionURL: "x-apple.systempreferences:com.apple.Sharing-Settings.extension"))

        // Screen from the iPhone app
        list.append(CGPreflightScreenCaptureAccess()
            ? Check(id: "screenrecording", title: "Screen Recording is allowed", state: .ok,
                    detail: "The iPhone app can show the Mac's screen.")
            : Check(id: "screenrecording", title: "Screen Recording isn't allowed", state: .warning,
                    detail: "Needed to see the Mac's screen from the iPhone app. macOS asks once; turn Notchy on in the list it opens.",
                    actionTitle: "Allow", actionURL: "notchy:screen-recording"))
        list.append(AXIsProcessTrusted()
            ? Check(id: "accessibility", title: "Accessibility is allowed", state: .ok,
                    detail: "The iPhone app can click and type on the Mac's screen.")
            : Check(id: "accessibility", title: "Accessibility isn't allowed", state: .warning,
                    detail: "Needed to click and type on the Mac's screen from the iPhone app (watching works without it).",
                    actionTitle: "Allow", actionURL: "notchy:accessibility"))

        // Staying up
        let loginItem = SMAppService.mainApp.status == .enabled
        list.append(loginItem
            ? Check(id: "login", title: "Notchy opens at login", state: .ok, detail: "It comes back after a restart (once you're logged in).")
            : Check(id: "login", title: "Notchy doesn't open at login", state: .warning,
                    detail: "After a restart or logout, remote access stays down until Notchy is opened.", actionTitle: "Open at login", actionURL: "notchy:login-item"))
        list.append(ready.isOn
            ? Check(id: "ready", title: "Remote Ready is on", state: .ok, detail: ready.lastMessage ?? "The Mac stays awake on the charger.")
            : Check(id: "ready", title: "Remote Ready is off", state: .warning, detail: "The Mac may go to sleep and become unreachable.", actionTitle: "Turn on", actionURL: "notchy:remote-ready"))
        switch ready.power.onAC {
        case true?:
            list.append(Check(id: "power", title: "On the charger", state: .ok, detail: ready.power.batteryPercent.map { "Battery \($0) %." } ?? ""))
        case false?:
            list.append(Check(id: "power", title: "On battery", state: .warning, detail: "Connect the charger: on battery the Mac sleeps with the lid closed and at \(RemoteReady.minimumBatteryPercent) %."))
        case nil:
            break
        }
        list.append(ready.helperInstalled
            ? Check(id: "lid", title: "Lid helper installed", state: .ok, detail: "With Remote Ready on and the charger connected, closing the lid doesn't sleep the Mac.")
            : Check(id: "lid", title: "Lid helper not installed", state: .warning,
                    detail: "Without it, closing the lid sleeps the Mac even on the charger. Leave the lid open, or install the helper.", actionTitle: "Install", actionURL: "notchy:lid-helper"))
        if Self.automaticMacOSUpdates() {
            list.append(Check(id: "updates", title: "macOS installs updates automatically", state: .warning,
                              detail: "An update restart with FileVault on waits at the disk password screen, with no network. Turn off automatic macOS updates while away.",
                              actionTitle: "Open Software Update", actionURL: "x-apple.systempreferences:com.apple.Software-Update-Settings.extension"))
        }

        // iOS build
        if let info = access.server.mobileBuildInfo(), let expires = info.expiresAt {
            let days = Int((expires - Date().timeIntervalSince1970) / 86400)
            list.append(Check(id: "build", title: days >= 0 ? "iPhone app build expires in \(days) days" : "iPhone app build expired",
                              state: days < 0 ? .problem : (days < 30 ? .warning : .ok),
                              detail: days < 30 ? "Run scripts/build-mobile.sh and install the update from the app or Safari." : "Version \(info.version ?? "?")."))
        }
        checks = list
    }

    /// Whether something accepts connections on 127.0.0.1:<port>.
    static func portOpen(_ port: UInt16) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            var finished = false
            let finish: (Bool) -> Void = { result in
                guard !finished else { return }
                finished = true
                connection.cancel()
                continuation.resume(returning: result)
            }
            connection.stateUpdateHandler = { state in
                MainActor.assumeIsolated {
                    switch state {
                    case .ready: finish(true)
                    case .failed, .waiting: finish(false)
                    default: break
                    }
                }
            }
            connection.start(queue: .main)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { finish(false) }
        }
    }

    static func automaticMacOSUpdates() -> Bool {
        let defaults = UserDefaults(suiteName: "/Library/Preferences/com.apple.SoftwareUpdate")
        return defaults?.bool(forKey: "AutomaticallyInstallMacOSUpdates") ?? false
    }

    /// Handles the `notchy:` pseudo-URLs used by some rows, and real URLs otherwise.
    func perform(_ check: Check) {
        guard let url = check.actionURL else { return }
        switch url {
        case "notchy:login-item":
            try? SMAppService.mainApp.register()
        case "notchy:remote-ready":
            RemoteReady.shared.setOn(true)
        case "notchy:screen-recording":
            // Adds Notchy to the list (and asks, the first time), then opens it.
            if !CGRequestScreenCaptureAccess() {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
            }
        case "notchy:accessibility":
            let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            if !AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary) {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            }
        case "notchy:lid-helper":
            Task { _ = await RemoteReady.shared.installHelper(); await run() }
            return
        default:
            if let target = URL(string: url) { NSWorkspace.shared.open(target) }
        }
        Task { await run() }
    }
}
