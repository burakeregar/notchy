import SwiftUI

/// Power, Keep Awake, Remote Ready, app updates, wake relay and pairing for one Mac.
struct MacControlsView: View {
    var macId: UUID

    private var manager = ConnectionManager.shared
    private var store = PairingStore.shared

    init(macId: UUID) {
        self.macId = macId
    }

    var body: some View {
        if let connection = manager.connection(macId), let pairing = store.pairing(macId) {
            MacControlsForm(connection: connection, pairing: pairing)
        } else {
            ContentUnavailableView("Mac Not Found", systemImage: "laptopcomputer.slash")
        }
    }
}

private struct MacControlsForm: View {
    var connection: MacConnection
    var pairing: Pairing

    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @State private var relayURL = ""
    @State private var relaySecret = ""
    @State private var relaySaved = false
    @State private var showRepair = false
    @State private var confirmForget = false
    @State private var waitingForInstall = false

    var body: some View {
        Form {
            if let notice = connection.notice {
                Section {
                    Label(notice, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                }
            }
            if connection.phase != .ready {
                Section {
                    HStack(spacing: 8) {
                        PhaseDot(phase: connection.phase)
                        Text(connection.phase.label)
                        Spacer()
                        Button("Reconnect") { connection.reconnectNow() }
                            .buttonStyle(.borderless)
                    }
                    if connection.phase.isUnreachable { WakeMacButton(pairing: pairing) }
                } footer: {
                    if connection.mac != nil { Text("Showing the last known state.") }
                }
            }

            Section {
                NavigationLink(value: Route.screenSharing(pairing.id)) {
                    Label("Unlock Mac", systemImage: "lock.open.display")
                }
            } footer: {
                Text("Types your Mac password on the lock screen through macOS Screen Sharing. Works even when Notchy isn't responding.")
            }

            if let mac = connection.mac {
                powerSection(mac)
                keepAwakeSection(mac)
                remoteReadySection(mac)
                if !mac.otherClients.isEmpty {
                    Section("Also Connected") {
                        ForEach(mac.otherClients, id: \.self) { name in
                            Label(name, systemImage: "iphone.radiowaves.left.and.right")
                        }
                    }
                }
                appSection(mac)
            } else {
                appSection(nil)
            }

            wakeRelaySection
            pairingSection
        }
        .navigationTitle("Mac Controls")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            relayURL = pairing.wakeRelayURL ?? ""
            relaySecret = pairing.wakeRelaySecret ?? ""
        }
        .onChange(of: connection.installURL) { _, url in
            guard let url, waitingForInstall else { return }
            waitingForInstall = false
            connection.installURL = nil
            openURL(url)
        }
        .onChange(of: connection.notice) { _, notice in
            if notice != nil { waitingForInstall = false }
        }
        .sheet(isPresented: $showRepair) {
            PairingView(replacing: pairing)
        }
        .confirmationDialog("Forget \(pairing.macName)?", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Forget", role: .destructive) {
                dismiss()
                ConnectionManager.shared.remove(pairing.id)
            }
        } message: {
            Text("This deletes the pairing key on this iPhone. Also revoke the device in Notchy's Remote settings on the Mac.")
        }
    }

    // MARK: Sections

    private func powerSection(_ mac: RemoteMacState) -> some View {
        Section("Power") {
            if let onAC = mac.onACPower {
                LabeledContent("Power source") {
                    Label(onAC ? "Charger" : "Battery", systemImage: mac.powerSymbol)
                }
            }
            if let percent = mac.batteryPercent {
                LabeledContent("Battery", value: "\(percent) %" + (mac.charging == true ? ", charging" : ""))
            }
            if let lidClosed = mac.lidClosed {
                LabeledContent("Lid", value: lidClosed ? "Closed" : "Open")
            }
            LabeledContent("Thermal state") {
                Text(mac.thermalState.capitalized)
                    .foregroundStyle(mac.thermalState == "serious" || mac.thermalState == "critical" ? .red : .secondary)
            }
            LabeledContent("Mac idle for", value: formatIdle(mac.userIdleSeconds))
        }
    }

    private func keepAwakeSection(_ mac: RemoteMacState) -> some View {
        Section {
            LabeledContent("Keep Awake") {
                if let keepAwake = mac.keepAwake {
                    if let endsAt = keepAwake.endsAt {
                        TimelineView(.periodic(from: .now, by: 30)) { context in
                            let left = endsAt - context.date.timeIntervalSince1970
                            Text("Until \(Date(timeIntervalSince1970: endsAt).formatted(date: .omitted, time: .shortened)) (\(formatElapsed(left)) left)")
                        }
                    } else {
                        Text("Until stopped")
                    }
                } else {
                    Text("Off")
                }
            }
            Menu {
                Button("Off") { connection.setKeepAwake("off") }
                Button("Until Stopped") { connection.setKeepAwake("on") }
                Button("1 Hour") { connection.setKeepAwake("1") }
                Button("3 Hours") { connection.setKeepAwake("3") }
                Button("5 Hours") { connection.setKeepAwake("5") }
            } label: {
                Label("Change Keep Awake", systemImage: "cup.and.saucer")
            }
            .disabled(!connection.canWrite)
        } footer: {
            Text("Keeps the Mac and its display awake, like the menu in the Mac's status item.")
        }
    }

    private func remoteReadySection(_ mac: RemoteMacState) -> some View {
        Section {
            Toggle(isOn: Binding(get: { mac.remoteReady }, set: { connection.setRemoteReady($0) })) {
                Label("Remote Ready", systemImage: "antenna.radiowaves.left.and.right")
            }
            .disabled(!connection.canWrite)
            LabeledContent("Lid-closed mode", value: mac.lidClosedModeActive ? "Active" : "Off")
            if !mac.lidHelperInstalled {
                Label("The lid helper isn't approved on the Mac, so closing the lid will sleep it.", systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        } footer: {
            Text("Keeps the Mac reachable: no system sleep on the charger, the lid can close while charging, and on battery it sleeps at 20 %.")
        }
    }

    private func appSection(_ mac: RemoteMacState?) -> some View {
        Section("iPhone App") {
            LabeledContent("This build", value: BuildInfo.displayVersion)
            if let expiry = BuildInfo.provisioningExpiry {
                LabeledContent("Expires") {
                    Text(expiry.formatted(date: .abbreviated, time: .omitted))
                        .foregroundStyle(BuildInfo.expiresSoon ? .orange : .secondary)
                }
            }
            if let mac, let version = mac.mobileBuildVersion {
                LabeledContent("On the Mac") {
                    HStack(spacing: 4) {
                        Text(version)
                        if BuildInfo.isNewer(version) {
                            Text("New").font(.caption.weight(.semibold)).foregroundStyle(.green)
                        }
                    }
                }
                if let expires = mac.mobileBuildExpiresAt {
                    LabeledContent("Its build expires", value: Date(timeIntervalSince1970: expires).formatted(date: .abbreviated, time: .omitted))
                }
            }
            Button {
                waitingForInstall = true
                connection.installURL = nil
                connection.requestInstall()
            } label: {
                HStack {
                    Label("Update App", systemImage: "arrow.down.app")
                    Spacer()
                    if waitingForInstall && connection.installURL == nil { ProgressView() }
                }
            }
            .disabled(!connection.canWrite)
        }
    }

    private var wakeRelaySection: some View {
        Section {
            TextField("Wake relay URL", text: $relayURL)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.body.monospaced())
            SecureField("Relay secret", text: $relaySecret)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button(relaySaved ? "Saved" : "Save Relay Settings") { saveRelay() }
                .disabled(relaySaved)
            WakeMacButton(pairing: pairing)
        } header: {
            Text("Wake Relay")
        } footer: {
            Text("Optional. A sleeping Mac is off the tailnet; a relay on the home network (a Raspberry Pi or NAS) can send it a Wake-on-LAN packet. Example: http://pi.tail1234.ts.net:8787")
        }
        .onChange(of: relayURL) { relaySaved = false }
        .onChange(of: relaySecret) { relaySaved = false }
    }

    private var pairingSection: some View {
        Section("Pairing") {
            LabeledContent("Address", value: pairing.hostHeader)
            if let owner = pairing.ownerLogin {
                LabeledContent("Tailscale login", value: owner)
            }
            LabeledContent("Paired", value: pairing.pairedAt.formatted(date: .abbreviated, time: .shortened))
            LabeledContent("Key", value: pairing.keyKind == .secureEnclave ? "Secure Enclave" : "Software (simulator)")
            Button("Pair Again", systemImage: "qrcode.viewfinder") { showRepair = true }
            Button("Forget This Mac", systemImage: "trash", role: .destructive) { confirmForget = true }
        }
    }

    // MARK: Helpers

    private func saveRelay() {
        let url = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        PairingStore.shared.update(pairing.id) { $0.wakeRelayURL = url.isEmpty ? nil : url }
        do {
            try KeychainStore.setString(relaySecret, account: pairing.relaySecretAccount)
            relaySaved = true
        } catch {
            connection.showNotice(error.localizedDescription)
        }
    }

    private func formatIdle(_ seconds: Double) -> String {
        if seconds < 60 { return "Active now" }
        return formatElapsed(seconds).replacingOccurrences(of: #" \d+s$"#, with: "", options: .regularExpression)
    }
}
