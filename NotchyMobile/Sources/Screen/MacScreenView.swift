import SwiftUI

/// The Mac's whole screen: watch it, click, scroll and type. Full-access pairings only.
struct MacScreenView: View {
    var macId: UUID

    private var manager = ConnectionManager.shared

    init(macId: UUID) {
        self.macId = macId
    }

    var body: some View {
        if let connection = manager.connection(macId) {
            ScreenContent(connection: connection)
        } else {
            ContentUnavailableView("Mac Not Found", systemImage: "laptopcomputer.slash")
        }
    }
}

private struct ScreenContent: View {
    var connection: MacConnection
    @State private var session: ScreenSession
    @State private var keyboardShown = false
    @State private var showHelp = false
    @State private var showSwitcher = false
    /// False while another screen (Unlock Mac) is pushed on top: coming back from Face ID
    /// mustn't restart a stream nobody sees.
    @State private var isVisible = false
    @Environment(\.scenePhase) private var scenePhase

    init(connection: MacConnection) {
        self.connection = connection
        _session = State(initialValue: ScreenSession(connection: connection))
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black.ignoresSafeArea()
                ScreenCanvas(session: session, keyboardShown: $keyboardShown)
                    .ignoresSafeArea(.container, edges: keyboardShown ? [.horizontal, .bottom] : .horizontal)
                overlays
            }
            if !keyboardShown {
                ScreenActionBar(session: session, showSwitcher: $showSwitcher, keyboardShown: $keyboardShown)
            }
        }
        .navigationTitle(connection.pairing?.macName ?? "Screen")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                // The bar under the screen opens it; this closes it, since the bar is hidden then.
                if keyboardShown {
                    Button("Hide Keyboard", systemImage: "keyboard.chevron.compact.down") { keyboardShown = false }
                }
                Menu {
                    Picker("Quality", selection: $session.quality) {
                        ForEach(ScreenSession.Quality.allCases) { quality in
                            Text(quality.label).tag(quality)
                        }
                    }
                    Button("Switch Window", systemImage: "rectangle.stack") { showSwitcher = true }
                    Button("Refresh Picture", systemImage: "arrow.clockwise") { session.requestKeyframe() }
                    Button("Gestures", systemImage: "hand.tap") { showHelp = true }
                } label: {
                    Label("Options", systemImage: "ellipsis")
                }
            }
        }
        .sheet(isPresented: $showHelp) { GestureHelp() }
        .sheet(isPresented: $showSwitcher) { WindowSwitcherSheet(session: session) }
        .onAppear {
            isVisible = true
            ScreenSharingStore.shared.retain(connection.pairingId)
            session.start()
        }
        #if DEBUG
        .onChange(of: session.phase) { _, phase in
            // -autoSwitcher opens the window switcher once the picture arrives (for testing).
            if phase == .streaming, ProcessInfo.processInfo.arguments.contains("-autoSwitcher") { showSwitcher = true }
        }
        #endif
        .onDisappear {
            isVisible = false
            ScreenSharingStore.shared.release(connection.pairingId)
            session.stop()
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: if isVisible, session.phase == .idle { session.start() }
            case .background: session.stop()
            default: break
            }
        }
    }

    @ViewBuilder private var overlays: some View {
        VStack(spacing: 8) {
            Spacer()
            if let notice = session.notice {
                ScreenBanner(systemImage: "exclamationmark.triangle", text: notice, tint: .orange)
            }
            if let sharing = ScreenSharingStore.shared.existing(connection.pairingId),
               sharing.passwordSent, sharing.phase == .connected {
                // macOS locks the Mac again when Screen Sharing disconnects.
                HStack(spacing: 10) {
                    ScreenBanner(systemImage: "lock.open",
                                 text: "Unlock Mac keeps the Mac unlocked. It locks again when you leave this screen.",
                                 tint: .green)
                    Button("Lock Now") { sharing.stop() }
                        .buttonStyle(.bordered)
                        .tint(.white)
                }
            }
            if session.phase == .streaming, let state = session.state {
                if state.locked {
                    ScreenBanner(systemImage: "lock.fill",
                                 text: "The Mac is locked. macOS ignores this screen's typing on the lock screen; Unlock Mac uses Screen Sharing, which it accepts.",
                                 tint: .yellow)
                    NavigationLink(value: Route.screenSharing(connection.pairingId)) {
                        Label("Unlock Mac", systemImage: "lock.open.fill")
                            .font(.headline)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                } else if !state.canControl {
                    ScreenBanner(systemImage: "hand.raised",
                                 text: "Watching only. To click and type, allow Notchy under Privacy & Security → Accessibility on the Mac.",
                                 tint: .yellow)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 12)

        switch session.phase {
        case .idle, .starting:
            ProgressView("Connecting to the screen…")
                .tint(.white)
                .foregroundStyle(.white)
        case .paused:
            VStack(spacing: 10) {
                ProgressView()
                Text(connection.phase.label)
            }
            .foregroundStyle(.white)
        case .stopped(let code, let message):
            ContentUnavailableView {
                Label(stoppedTitle(code), systemImage: code == "screen_permission" ? "rectangle.dashed.badge.record" : "display")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") { session.start() }
                    .buttonStyle(.borderedProminent)
            }
        case .streaming:
            EmptyView()
        }
    }

    private func stoppedTitle(_ code: String) -> String {
        switch code {
        case "screen_permission": "Screen Recording Not Allowed"
        case "mac_stopped": "Stopped on the Mac"
        case "screen_unsupported": "Update Notchy"
        default: "Screen Sharing Ended"
        }
    }
}

private struct ScreenBanner: View {
    var systemImage: String
    var text: String
    var tint: Color

    var body: some View {
        Label(text, systemImage: systemImage)
            .font(.footnote)
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .overlay(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2).fill(tint).frame(width: 3).padding(.vertical, 8)
            }
            .allowsHitTesting(false)
    }
}

private struct GestureHelp: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                row("hand.tap", "Tap", "Click. Tap again quickly for a double-click.")
                row("hand.tap.fill", "Two-finger tap", "Right-click.")
                row("hand.point.up.left", "Touch and hold, then move", "Drag: press, move and let go.")
                row("hand.draw", "Two-finger drag", "Scroll.")
                row("arrow.up.left.and.arrow.down.right", "Pinch", "Zoom in and out. While zoomed, drag with one finger to move around.")
                row("rectangle.stack", "Windows", "Lists every open app and window on the Mac. Tap one to bring it to the front.")
                row("rectangle.3.group", "Mission Control and Desktop", "Show all windows side by side, or move them aside to see the desktop.")
                row("keyboard", "Keyboard", "Types on the Mac. The bar above it has Esc, Tab, arrows and ⌘ ⌥ ⌃ ⇧, which apply to the next key or click.")
            }
            .navigationTitle("Gestures")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func row(_ symbol: String, _ title: String, _ detail: String) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium))
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: symbol)
        }
    }
}
