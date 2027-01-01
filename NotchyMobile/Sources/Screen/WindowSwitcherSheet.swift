import SwiftUI
import UIKit

/// The bar under the Mac's screen: the few actions that are fiddly with gestures.
struct ScreenActionBar: View {
    var session: ScreenSession
    @Binding var showSwitcher: Bool
    @Binding var keyboardShown: Bool

    var body: some View {
        HStack(spacing: 0) {
            item("Windows", "rectangle.stack") { showSwitcher = true }
            item("Mission Control", "rectangle.3.group") { session.perform("missionControl") }
            item("Desktop", "menubar.dock.rectangle") { session.perform("showDesktop") }
            item("Keyboard", "keyboard") { keyboardShown = true }
        }
        .padding(.horizontal, 8)
        .padding(.top, 6)
        .padding(.bottom, 2)
        .background(.bar)
        .disabled(session.phase != .streaming)
    }

    private func item(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            VStack(spacing: 3) {
                Image(systemName: symbol)
                    .font(.system(size: 20, weight: .medium))
                    .frame(height: 24)
                Text(title)
                    .font(.caption2.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
    }
}

/// Every open app and window on the Mac. Tap one to bring it to the front.
struct WindowSwitcherSheet: View {
    var session: ScreenSession
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 10) {
                        BigActionButton(title: "Mission Control", symbol: "rectangle.3.group") { run("missionControl") }
                        BigActionButton(title: "Show Desktop", symbol: "menubar.dock.rectangle") { run("showDesktop") }
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
                ForEach(filteredApps) { app in
                    Section {
                        appRow(app)
                        if app.windows.count > 1 || !search.isEmpty && app.windows.count == 1 && !matches(app.name) {
                            ForEach(visibleWindows(of: app)) { window in
                                windowRow(window, in: app)
                            }
                        }
                    }
                }
                if !session.apps.isEmpty && filteredApps.isEmpty {
                    Text("Nothing matches \u{201C}\(search)\u{201D}.")
                        .foregroundStyle(.secondary)
                }
            }
            .listSectionSpacing(10)
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Find an app or window")
            .navigationTitle("Switch To")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .overlay {
                if session.apps.isEmpty && session.loadingWindows {
                    ProgressView("Loading windows…")
                }
            }
            .refreshable { session.requestWindows() }
            .onAppear { session.requestWindows() }
        }
        .presentationDetents([.large, .medium])
        .presentationDragIndicator(.visible)
    }

    // MARK: Rows

    /// One row per app. With a single window, tapping it opens that window.
    private func appRow(_ app: RemoteApp) -> some View {
        Button {
            if app.windows.count == 1, let window = app.windows.first {
                pick { session.focus(window) }
            } else {
                pick { session.focus(app) }
            }
        } label: {
            HStack(spacing: 12) {
                AppIcon(app: app, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(app.name)
                            .font(.body.weight(.semibold))
                        if app.isActive {
                            Text("In front")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.tint.opacity(0.25), in: Capsule())
                        }
                    }
                    Text(subtitle(for: app))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 2)
    }

    private func windowRow(_ window: RemoteWindow, in app: RemoteApp) -> some View {
        Button {
            pick { session.focus(window) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: window.minimized ? "arrow.down.right.and.arrow.up.left" : "macwindow")
                    .foregroundStyle(.secondary)
                    .frame(width: 40)
                Text(window.title.isEmpty ? "Untitled window" : window.title)
                    .lineLimit(2)
                Spacer(minLength: 0)
                if window.minimized {
                    Text("Minimized")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func subtitle(for app: RemoteApp) -> String {
        if app.isHidden { return "Hidden" }
        switch app.windows.count {
        case 0: return "No open windows"
        case 1:
            let title = app.windows[0].title
            return app.windows[0].minimized ? "Minimized: \(title)" : (title.isEmpty ? "1 window" : title)
        default: return "\(app.windows.count) windows"
        }
    }

    // MARK: Actions

    private func pick(_ action: () -> Void) {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        action()
        dismiss()
    }

    private func run(_ action: String) {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        session.perform(action)
        dismiss()
    }

    // MARK: Search

    private func matches(_ text: String) -> Bool {
        text.localizedCaseInsensitiveContains(search.trimmingCharacters(in: .whitespaces))
    }

    private var filteredApps: [RemoteApp] {
        guard !search.trimmingCharacters(in: .whitespaces).isEmpty else { return session.apps }
        return session.apps.filter { app in matches(app.name) || app.windows.contains { matches($0.title) } }
    }

    private func visibleWindows(of app: RemoteApp) -> [RemoteWindow] {
        guard !search.trimmingCharacters(in: .whitespaces).isEmpty, !matches(app.name) else { return app.windows }
        return app.windows.filter { matches($0.title) }
    }
}

private struct BigActionButton: View {
    var title: String
    var symbol: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 24, weight: .medium))
                Text(title)
                    .font(.footnote.weight(.semibold))
            }
            .frame(maxWidth: .infinity, minHeight: 72)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
    }
}

/// The app's icon from the Mac, decoded once.
private struct AppIcon: View {
    var app: RemoteApp
    var size: CGFloat

    var body: some View {
        if let image = Self.image(app) {
            Image(uiImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
        } else {
            RoundedRectangle(cornerRadius: size * 0.22)
                .fill(.quaternary)
                .frame(width: size, height: size)
                .overlay(Image(systemName: "app").foregroundStyle(.secondary))
        }
    }

    private static let cache = NSCache<NSString, UIImage>()

    private static func image(_ app: RemoteApp) -> UIImage? {
        let key = "\(app.bundleId ?? app.name)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let text = app.icon, let data = Data(base64Encoded: text), let image = UIImage(data: data) else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }
}
