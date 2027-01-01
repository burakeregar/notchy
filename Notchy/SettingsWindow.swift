import SwiftUI
import AppKit

enum SettingsTab: String, CaseIterable {
    case about = "About"
    case general = "General"
    case integrations = "Integrations"
    case remote = "Remote"

    var icon: String {
        switch self {
        case .general: return "gearshape"
        case .integrations: return "puzzlepiece"
        case .remote: return "iphone.radiowaves.left.and.right"
        case .about: return "info.circle"
        }
    }
}

struct SettingsContentView: View {
    @State private var selectedTab: SettingsTab
    var onShowNotchChanged: ((Bool) -> Void)?

    init(initialTab: SettingsTab = .about, onShowNotchChanged: ((Bool) -> Void)? = nil) {
        _selectedTab = State(initialValue: initialTab)
        self.onShowNotchChanged = onShowNotchChanged
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            AboutTab()
                .tabItem { Label(SettingsTab.about.rawValue, systemImage: SettingsTab.about.icon) }
                .tag(SettingsTab.about)

            GeneralTab(onShowNotchChanged: onShowNotchChanged)
                .tabItem { Label(SettingsTab.general.rawValue, systemImage: SettingsTab.general.icon) }
                .tag(SettingsTab.general)

            IntegrationsTab()
                .tabItem { Label(SettingsTab.integrations.rawValue, systemImage: SettingsTab.integrations.icon) }
                .tag(SettingsTab.integrations)

            RemoteSettingsTab()
                .tabItem { Label(SettingsTab.remote.rawValue, systemImage: SettingsTab.remote.icon) }
                .tag(SettingsTab.remote)
        }
        .frame(width: selectedTab == .remote ? 600 : 450, height: selectedTab == .remote ? 640 : 240)
        .onReceive(NotificationCenter.default.publisher(for: .NotchyShowSettingsTab)) { note in
            if let tab = note.object as? SettingsTab { selectedTab = tab }
        }
    }
}

struct GeneralTab: View {
    @Bindable private var settings = SettingsManager.shared
    var onShowNotchChanged: ((Bool) -> Void)?

    var body: some View {
        Form {
            Toggle("Show notch overlay", isOn: $settings.showNotch)
                .onChange(of: settings.showNotch) { _, newValue in
                    onShowNotchChanged?(newValue)
                }
            Toggle("Enable sounds", isOn: $settings.soundsEnabled)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct IntegrationsTab: View {
    @Bindable private var settings = SettingsManager.shared

    var body: some View {
        Form {
            Toggle(isOn: $settings.xcodeIntegrationEnabled) {
                Text("Xcode")
                Text("Detect Xcode projects automatically")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Toggle(isOn: $settings.claudeIntegrationEnabled) {
                Text("Claude")
                Text("Shows real-time status updates")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct AboutTab: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 64, height: 64)

            Text("Notchy")
                .font(.title2.bold())

            Text("by Adam Lyttle")
                .font(.body)
                .foregroundStyle(.secondary)

            Button("github.com/adamlyttleapps") {
                if let url = URL(string: "https://github.com/adamlyttleapps") {
                    NSWorkspace.shared.open(url)
                }
            }
            .buttonStyle(.link)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

class SettingsWindowController {
    static let shared = SettingsWindowController()
    private var window: NSWindow?

    func show(tab: SettingsTab? = nil, onShowNotchChanged: @escaping (Bool) -> Void) {
        if let tab { NotificationCenter.default.post(name: .NotchyShowSettingsTab, object: tab) }
        if let existing = window {
            existing.level = .floating
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let content = SettingsContentView(initialTab: tab ?? .about, onShowNotchChanged: onShowNotchChanged)
        let hostingView = NSHostingView(rootView: content)

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 450, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "Notchy Settings"
        win.contentView = hostingView
        win.center()
        win.isReleasedWhenClosed = false
        win.level = .floating
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        window = win
    }
}


extension Notification.Name {
    static let NotchyShowSettingsTab = Notification.Name("NotchyShowSettingsTab")
}
