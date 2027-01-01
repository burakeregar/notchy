import SwiftUI

/// The paired Macs.
struct MacsListView: View {
    private var store = PairingStore.shared
    private var manager = ConnectionManager.shared
    @State private var showPairing = false
    @State private var pendingForget: Pairing?

    var body: some View {
        List {
            if BuildInfo.expiresSoon {
                Section { BuildBanner() }
            }
            if !manager.isNetworkAvailable {
                Section {
                    Label("No network connection", systemImage: "wifi.slash")
                        .foregroundStyle(.secondary)
                }
            }
            if !store.pairings.isEmpty {
                Section {
                    ForEach(store.pairings) { pairing in
                        NavigationLink(value: Route.mac(pairing.id)) {
                            MacRow(pairing: pairing, connection: manager.connection(pairing.id))
                        }
                        .swipeActions {
                            Button("Forget", role: .destructive) { pendingForget = pairing }
                        }
                        .contextMenu {
                            Button("Reconnect", systemImage: "arrow.clockwise") {
                                manager.connection(pairing.id)?.reconnectNow()
                            }
                            Button("Forget", systemImage: "trash", role: .destructive) { pendingForget = pairing }
                        }
                    }
                } footer: {
                    Text("Pull down to reconnect.")
                }
            }
        }
        .overlay {
            if store.pairings.isEmpty {
                ContentUnavailableView {
                    Label("No Macs Yet", systemImage: "laptopcomputer")
                } description: {
                    Text("On your Mac, open Notchy's Remote settings and choose Pair a Device, or run `notchy pair` over SSH. Then scan the code here.")
                } actions: {
                    Button("Add Mac") { showPairing = true }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .navigationTitle("Macs")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showPairing = true
                } label: {
                    Label("Add Mac", systemImage: "plus")
                }
            }
        }
        .refreshable { manager.reconnectAll() }
        #if DEBUG
        .onAppear { if DebugDemo.showsPairing { showPairing = true } }
        #endif
        .sheet(isPresented: $showPairing) {
            PairingView(replacing: nil)
        }
        .confirmationDialog(
            "Forget \(pendingForget?.macName ?? "this Mac")?",
            isPresented: Binding(get: { pendingForget != nil }, set: { if !$0 { pendingForget = nil } }),
            titleVisibility: .visible,
            presenting: pendingForget
        ) { pairing in
            Button("Forget", role: .destructive) { manager.remove(pairing.id) }
        } message: { _ in
            Text("This deletes the pairing key on this iPhone. Also revoke the device in Notchy's Remote settings on the Mac.")
        }
    }
}

struct MacRow: View {
    var pairing: Pairing
    var connection: MacConnection?

    var body: some View {
        let phase = connection?.phase ?? .idle
        HStack(spacing: 12) {
            Image(systemName: "laptopcomputer")
                .font(.title2)
                .foregroundStyle(phase == .ready ? Color.primary : Color.secondary)
                .frame(width: 36)
            VStack(alignment: .leading, spacing: 3) {
                Text(pairing.macName)
                    .font(.headline)
                Text(pairing.hostHeader)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 6) {
                    PhaseDot(phase: phase)
                    Text(phase.label)
                    if phase == .ready, let mac = connection?.mac {
                        if let percent = mac.batteryPercent {
                            Image(systemName: mac.powerSymbol)
                            Text("\(percent) %")
                        } else if mac.onACPower == true {
                            Image(systemName: mac.powerSymbol)
                        }
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                if phase == .ready, let tabs = connection?.tabs, !tabs.isEmpty {
                    let working = tabs.filter { $0.status == "working" }.count
                    let waiting = tabs.filter { $0.status == "waitingForInput" }.count
                    HStack(spacing: 4) {
                        Text("\(tabs.count) tab\(tabs.count == 1 ? "" : "s")")
                        if working > 0 { Text("· \(working) working") }
                        if waiting > 0 { Text("· \(waiting) waiting").foregroundStyle(.orange) }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 4)
    }
}
