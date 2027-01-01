import SwiftUI

@main
struct NotchyMobileApp: App {
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .preferredColorScheme(.dark)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            ConnectionManager.shared.scenePhaseChanged(phase)
        }
    }
}

/// Navigation destinations.
enum Route: Hashable {
    case mac(UUID)
    case terminal(mac: UUID, tab: UUID)
    case controls(UUID)
    case screen(UUID)
    case screenSharing(UUID)
}

struct RootView: View {
    @State private var path: [Route] = []
    private var gate = BiometricGate.shared

    var body: some View {
        NavigationStack(path: $path) {
            MacsListView()
                .navigationDestination(for: Route.self) { route in
                    switch route {
                    case .mac(let id): TabsView(macId: id)
                    case .terminal(let mac, let tab): TerminalScreen(macId: mac, tabId: tab)
                    case .controls(let id): MacControlsView(macId: id)
                    case .screen(let id): MacScreenView(macId: id)
                    case .screenSharing(let id): ScreenSharingView(macId: id)
                    }
                }
        }
        .overlay {
            if gate.isLocked {
                LockOverlay()
                    .transition(.opacity)
            }
        }
        .animation(.default, value: gate.isLocked)
        #if DEBUG
        .onAppear { if let route = DebugDemo.initialPath { path = route } }
        .task {
            guard let pairing = await DebugDemo.autoPair() else { return }
            path = [.mac(pairing.id)]
            if ProcessInfo.processInfo.arguments.contains("-autoUnlock") {
                path = [.mac(pairing.id), .screenSharing(pairing.id)]
                return
            }
            if ProcessInfo.processInfo.arguments.contains("-autoScreen") {
                path = [.mac(pairing.id), .screen(pairing.id)]
                return
            }
            for _ in 0..<50 {
                if let tab = ConnectionManager.shared.connection(pairing.id)?.tabs.last {
                    path = [.mac(pairing.id), .terminal(mac: pairing.id, tab: tab.id)]
                    return
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        #endif
    }
}
