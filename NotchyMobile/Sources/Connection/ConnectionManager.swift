import Foundation
import Network
import Observation
import SwiftUI

/// One `MacConnection` per pairing; connects in the foreground, disconnects in the
/// background, and reconnects on network changes.
@Observable
final class ConnectionManager {
    static let shared = ConnectionManager()

    private(set) var connections: [UUID: MacConnection] = [:]
    private(set) var isNetworkAvailable = true

    @ObservationIgnored private var isActive = false
    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private var lastPathKey: String?

    private init() {
        #if DEBUG
        DebugDemo.install()
        #endif
        sync()
        monitor.pathUpdateHandler = { path in
            let satisfied = path.status == .satisfied
            let key = satisfied
                ? [NWInterface.InterfaceType.wifi, .cellular, .wiredEthernet, .other]
                    .filter { path.usesInterfaceType($0) }
                    .map { "\($0)" }
                    .joined(separator: ",")
                : "none"
            Task { @MainActor in
                ConnectionManager.shared.pathChanged(satisfied: satisfied, key: key)
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.eregar.notchy.remote.path"))
    }

    func connection(_ id: UUID) -> MacConnection? { connections[id] }

    /// Creates connections for new pairings and drops those of removed ones.
    func sync() {
        let ids = Set(PairingStore.shared.pairings.map(\.id))
        for (id, connection) in connections where !ids.contains(id) {
            connection.disconnect()
            connections[id] = nil
        }
        for id in ids where connections[id] == nil {
            let connection = MacConnection(pairingId: id)
            connections[id] = connection
            if isActive { connection.connect() }
        }
    }

    func add(_ pairing: Pairing) {
        PairingStore.shared.upsert(pairing)
        sync()
        // A re-pairing reuses the id: reconnect with the new key.
        connections[pairing.id]?.reconnectNow()
    }

    func remove(_ id: UUID) {
        connections[id]?.disconnect()
        PairingStore.shared.remove(id)
        sync()
    }

    func reconnectAll() {
        for connection in connections.values { connection.reconnectNow() }
    }

    /// After the lock overlay's Unlock.
    func reconnectLocked() {
        for connection in connections.values where connection.phase == .locked {
            connection.reconnectNow()
        }
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            guard !isActive else { return }
            isActive = true
            BiometricGate.shared.refreshLockState()
            for connection in connections.values { connection.ensureConnected() }
        case .background:
            guard isActive else { return }
            isActive = false
            for connection in connections.values { connection.disconnect() }
        default:
            break
        }
    }

    private func pathChanged(satisfied: Bool, key: String) {
        isNetworkAvailable = satisfied
        defer { lastPathKey = key }
        guard satisfied, isActive, lastPathKey != nil, key != lastPathKey else { return }
        for connection in connections.values { connection.probe() }
    }
}
