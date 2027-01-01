import SwiftUI
import Combine
import AppKit

/// Settings → Remote: on/off, pairing, devices, Remote Ready and the setup checklist.
struct RemoteSettingsTab: View {
    @State private var access = RemoteAccess.shared
    @State private var ready = RemoteReady.shared
    @State private var checks = RemoteSetupChecks.shared
    @State private var showingPairing = false
    @State private var helperMessage: String?
    @State private var wifiAddress: String?
    @State private var cliMessage: String?
    @State private var portText = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                accessSection
                Divider()
                devicesSection
                Divider()
                readySection
                Divider()
                checklistSection
                Divider()
                commandLineSection
            }
            .padding(20)
        }
        .sheet(isPresented: $showingPairing) {
            PairingSheet(access: access) { showingPairing = false }
        }
        .task {
            portText = String(access.httpsPort)
            await access.tailscale.refresh()
            if checks.checks.isEmpty { await checks.run() }
        }
    }

    // MARK: Remote access

    private var accessSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { access.isEnabled }, set: { on in Task { await access.setEnabled(on) } })) {
                Text("Remote access").font(.headline)
                Text("Reach your tabs from your iPhone over Tailscale. Only your own Tailscale account, and only devices you pair, can connect.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .toggleStyle(.switch)
            statusLine
            HStack(spacing: 6) {
                Text("HTTPS port on the tailnet").font(.caption).foregroundStyle(.secondary)
                TextField("8443", text: $portText)
                    .frame(width: 60)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { if let port = Int(portText) { Task { await access.setHTTPSPort(port) } } }
            }
        }
    }

    @ViewBuilder private var statusLine: some View {
        switch access.phase {
        case .off:
            Label("Off", systemImage: "circle").foregroundStyle(.secondary).font(.callout)
        case .starting:
            Label("Starting…", systemImage: "hourglass").font(.callout)
        case .running:
            VStack(alignment: .leading, spacing: 4) {
                Label("On", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.callout)
                if let url = access.publicURL {
                    HStack {
                        Text(url).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        Button("Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(url, forType: .string)
                        }.controlSize(.small)
                    }
                }
                if let warning = access.portWarning {
                    HStack(alignment: .top) {
                        Label(warning, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                        Button("Dismiss") { access.portWarning = nil }.controlSize(.small)
                    }
                }
                let clients = access.server.readyClients.compactMap { $0.device?.name }
                if !clients.isEmpty {
                    Label("Connected now: \(clients.joined(separator: ", "))", systemImage: "iphone.radiowaves.left.and.right")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
        case .needsApproval(let url, let message):
            VStack(alignment: .leading, spacing: 4) {
                Label("Tailscale needs your approval", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout)
                Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(4)
                HStack {
                    Button("Open approval page") { if let u = URL(string: url) { NSWorkspace.shared.open(u) } }
                    Button("Try again") { Task { await access.periodicCheck() } }
                }.controlSize(.small)
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 4) {
                Label("Couldn't turn on", systemImage: "xmark.octagon.fill").foregroundStyle(.red).font(.callout)
                Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(5).textSelection(.enabled)
                Button("Try again") { Task { await access.setEnabled(true) } }.controlSize(.small)
            }
        }
    }

    // MARK: Devices

    private var devicesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Paired devices").font(.headline)
                Spacer()
                Button("Pair a device…") {
                    access.createPairingCode()
                    showingPairing = true
                }
                .disabled(access.phase != .running)
            }
            let devices = access.server.devices.devices
            if devices.isEmpty {
                Text("None yet. Pair the iPhone app and Safari, so you have two ways in.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(devices) { device in
                HStack {
                    Image(systemName: device.platform == "ios" ? "iphone" : "safari")
                        .frame(width: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(device.name)
                        Text(deviceDetail(device)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Remove", role: .destructive) { access.revoke(device) }
                        .controlSize(.small)
                }
            }
        }
    }

    private func deviceDetail(_ device: RemoteDevice) -> String {
        var parts = [device.platform == "ios" ? "iPhone app" : "Browser", device.scope == "full" ? "full control" : "view only"]
        if let seen = device.lastSeenAt {
            let formatter = RelativeDateTimeFormatter()
            parts.append("last used \(formatter.localizedString(for: seen, relativeTo: Date()))")
            if Date().timeIntervalSince(seen) > 90 * 86400 { parts.append("unused for 90+ days") }
        } else {
            parts.append("paired \(device.pairedAt.formatted(date: .abbreviated, time: .shortened))")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: Remote Ready

    private var readySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { ready.isOn }, set: { ready.setOn($0) })) {
                Text("Remote Ready").font(.headline)
                Text("Keeps the Mac reachable: no sleep on the charger (the display may sleep), no idle sleep on battery down to \(RemoteReady.minimumBatteryPercent) %.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .toggleStyle(.switch)
            if let message = ready.lastMessage {
                Text(message).font(.caption).foregroundStyle(.orange)
            }
            HStack {
                if ready.helperInstalled {
                    Label(ready.lidClosedModeActive ? "Lid-closed mode active" : "Lid helper installed", systemImage: "laptopcomputer")
                        .font(.caption)
                    Spacer()
                    Button("Remove lid helper") { Task { helperMessage = await ready.removeHelper() } }.controlSize(.small)
                } else {
                    Text("Lid helper: lets the Mac stay awake with the lid closed (on the charger, with Remote Ready on). Asks for your password once; allows only “pmset -a disablesleep 0/1”.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Install…") { Task { helperMessage = await ready.installHelper() } }.controlSize(.small)
                }
            }
            if let helperMessage { Text(helperMessage).font(.caption).foregroundStyle(.red) }
            HStack {
                Text("Wake relay (optional, scripts/wake-relay.py): this Mac's Wi-Fi address is \(wifiAddress ?? "unknown").")
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                Spacer()
                if let wifiAddress {
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(wifiAddress, forType: .string)
                    }.controlSize(.small)
                }
            }
        }
        .task { wifiAddress = await Self.wifiHardwareAddress() }
    }

    /// The Wi-Fi port's MAC address, for the Wake-on-LAN relay.
    nonisolated static func wifiHardwareAddress() async -> String? {
        let result = await TailscaleBridge.run("/usr/sbin/networksetup", ["-listallhardwareports"])
        guard result.status == 0 else { return nil }
        var inWiFi = false
        for line in result.output.split(separator: "\n") {
            if line.hasPrefix("Hardware Port:") { inWiFi = line.contains("Wi-Fi") || line.contains("AirPort") }
            if inWiFi, line.hasPrefix("Ethernet Address:") {
                return line.replacingOccurrences(of: "Ethernet Address:", with: "").trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    // MARK: Checklist

    private var checklistSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Check before leaving").font(.headline)
                Text(checks.summary).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(checks.isRunning ? "Checking…" : "Check now") { Task { await checks.run() } }
                    .disabled(checks.isRunning)
            }
            ForEach(checks.checks) { check in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: icon(check.state))
                        .foregroundStyle(color(check.state))
                        .frame(width: 16)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(check.title).font(.callout)
                        if !check.detail.isEmpty {
                            Text(check.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer()
                    if let title = check.actionTitle, check.state != .ok {
                        Button(title) { checks.perform(check) }.controlSize(.small)
                    }
                }
            }
        }
    }

    private func icon(_ state: RemoteSetupChecks.State) -> String {
        switch state {
        case .ok: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .problem: return "xmark.octagon.fill"
        case .unknown: return "questionmark.circle"
        }
    }

    private func color(_ state: RemoteSetupChecks.State) -> Color {
        switch state {
        case .ok: return .green
        case .warning: return .orange
        case .problem: return .red
        case .unknown: return .secondary
        }
    }

    // MARK: Command line

    private var commandLineSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Command line").font(.headline)
            Text("Over SSH, `notchy pair` prints a pairing code and QR code, and `notchy remote on` turns remote access back on.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Install `notchy` command") { cliMessage = CommandLineInstaller.install() }
                    .controlSize(.small)
                if let cliMessage { Text(cliMessage).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            }
        }
    }
}

/// Shows the pairing code and its QR code until it's used or expires.
struct PairingSheet: View {
    let access: RemoteAccess
    let onDone: () -> Void
    @State private var now = Date()
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    @State private var pairedName: String?
    @State private var viewOnly = false

    var body: some View {
        VStack(spacing: 14) {
            Text("Pair a device").font(.title2.bold())
            if pairedName == nil {
                Toggle("View only (can watch tabs, can't type or change anything)", isOn: $viewOnly)
                    .font(.caption)
                    .onChange(of: viewOnly) { _, value in access.createPairingCode(scope: value ? "view" : "full") }
            }
            if let pairedName {
                Label("\(pairedName) is paired.", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green).font(.title3)
            } else if let code = access.pairingCode, let url = access.pairingURL {
                Text("Scan with the iPhone camera or the Notchy app. It opens in Safari, or pairs the app.")
                    .font(.callout).multilineTextAlignment(.center).foregroundStyle(.secondary)
                if let image = QRCode.image(for: url, size: 220) {
                    Image(nsImage: image).interpolation(.none).resizable().frame(width: 220, height: 220)
                }
                Text(RemoteProtocol.formatPairingCode(code))
                    .font(.system(size: 28, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled)
                Text(url).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                if let expires = access.server.pairing.expiresAt {
                    Text("Valid for \(max(0, Int(expires.timeIntervalSince(now)))) s, once.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text("The code expired.").foregroundStyle(.secondary)
                Button("New code") { access.createPairingCode(scope: viewOnly ? "view" : "full") }
            }
            Button(pairedName == nil ? "Cancel" : "Done") {
                if pairedName == nil { access.pairingCancel() }
                onDone()
            }
            .keyboardShortcut(.defaultAction)
        }
        .padding(24)
        .frame(width: 380)
        .onReceive(timer) { now = $0 }
        .onReceive(NotificationCenter.default.publisher(for: .NotchyRemoteDevicePaired)) { note in
            pairedName = note.object as? String ?? "The device"
        }
    }
}

/// Links the bundled `notchy-cli.sh` as `notchy` in a folder on PATH.
enum CommandLineInstaller {
    static var scriptPath: String? {
        Bundle.main.path(forResource: "notchy-cli", ofType: "sh")
    }

    static func install() -> String {
        guard let script = scriptPath else { return "The script isn't in this build." }
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let candidates = ["/usr/local/bin", "/opt/homebrew/bin", home + "/.local/bin", home + "/bin"]
        for directory in candidates where fm.isWritableFile(atPath: directory) {
            let link = directory + "/notchy"
            try? fm.removeItem(atPath: link)
            do {
                try fm.createSymbolicLink(atPath: link, withDestinationPath: script)
                return "Linked \(link)"
            } catch {
                continue
            }
        }
        return "No writable folder on PATH. Run: sh '\(script)' pair"
    }
}
