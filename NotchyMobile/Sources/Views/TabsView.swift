import SwiftUI

/// One Mac's tabs, grouped like the Mac's tab bar.
struct TabsView: View {
    var macId: UUID

    private var manager = ConnectionManager.shared
    private var store = PairingStore.shared

    init(macId: UUID) {
        self.macId = macId
    }

    var body: some View {
        if let connection = manager.connection(macId), let pairing = store.pairing(macId) {
            TabsList(connection: connection, pairing: pairing)
        } else {
            ContentUnavailableView("Mac Not Found", systemImage: "laptopcomputer.slash")
        }
    }
}

private struct TabSection: Identifiable {
    var id: String
    var group: RemoteGroup?
    var tabs: [RemoteTab]
}

private struct TabsList: View {
    var connection: MacConnection
    var pairing: Pairing

    @State private var showRepair = false
    /// Sections collapsed on this phone (independent of the groups collapsed on the Mac).
    @State private var collapsed: Set<String> = []
    @State private var tabToClose: RemoteTab?

    var body: some View {
        List {
            ConnectionStatusSection(connection: connection, pairing: pairing, showRepair: $showRepair)

            if let notice = connection.notice {
                Section {
                    Label(notice, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                }
            }

            ForEach(sections) { section in
                Section {
                    if !isCollapsed(section) {
                        ForEach(section.tabs) { tab in
                            NavigationLink(value: Route.terminal(mac: pairing.id, tab: tab.id)) {
                                TabRow(tab: tab, canStart: connection.canWrite) {
                                    connection.startTab(tab.id)
                                }
                            }
                            .listRowBackground(tab.status == "waitingForInput" ? Color.orange.opacity(0.18) : nil)
                            .swipeActions(edge: .leading) {
                                if !tab.hasStarted && connection.canWrite {
                                    Button("Start") { connection.startTab(tab.id) }
                                        .tint(.green)
                                }
                            }
                            .swipeActions(edge: .trailing) {
                                if connection.canWrite {
                                    Button("Close", systemImage: "xmark") { tabToClose = tab }
                                        .tint(.red)
                                }
                            }
                            .contextMenu {
                                if connection.canWrite {
                                    if !tab.hasStarted {
                                        Button("Start", systemImage: "play") { connection.startTab(tab.id) }
                                    }
                                    Button("Close Tab", systemImage: "xmark", role: .destructive) { tabToClose = tab }
                                }
                            }
                        }
                    }
                } header: {
                    if section.group != nil || sections.count > 1 {
                        SectionHeader(section: section, isCollapsed: isCollapsed(section)) {
                            toggle(section)
                        }
                    }
                }
            }

            if connection.isReady && connection.tabs.isEmpty {
                Section {
                    Text("No tabs open on the Mac.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle(pairing.macName)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if connection.canWrite {
                    NavigationLink(value: Route.screen(pairing.id)) {
                        Label("Screen", systemImage: "display")
                    }
                }
                NavigationLink(value: Route.controls(pairing.id)) {
                    Label("Mac Controls", systemImage: "slider.horizontal.3")
                }
                newTabMenu
            }
            if sections.count > 1 {
                ToolbarItem(placement: .secondaryAction) {
                    if collapsed.isSuperset(of: sections.map(\.id)) {
                        Button("Expand All", systemImage: "rectangle.expand.vertical") { setCollapsed([]) }
                    } else {
                        Button("Collapse All", systemImage: "rectangle.compress.vertical") {
                            setCollapsed(Set(sections.map(\.id)))
                        }
                    }
                }
            }
        }
        .onAppear { collapsed = Self.loadCollapsed(for: pairing.id) }
        .closeTabConfirmation($tabToClose) { connection.closeTab($0.id) }
        .refreshable { connection.reconnectNow() }
        .sheet(isPresented: $showRepair) {
            PairingView(replacing: pairing)
        }
    }

    @ViewBuilder private var newTabMenu: some View {
        if connection.groups.isEmpty {
            Button {
                connection.createTab(groupId: nil)
            } label: {
                Label("New Tab", systemImage: "plus")
            }
            .disabled(!connection.canWrite)
        } else {
            Menu {
                Button("New Tab", systemImage: "plus") { connection.createTab(groupId: nil) }
                Section("In Group") {
                    ForEach(connection.groups) { group in
                        Button(group.name) { connection.createTab(groupId: group.id) }
                    }
                }
            } label: {
                Label("New Tab", systemImage: "plus")
            }
            .disabled(!connection.canWrite)
        }
    }

    // MARK: - Collapsing

    /// Only a section with a header can be collapsed (a lone ungrouped section has none).
    private func isCollapsed(_ section: TabSection) -> Bool {
        collapsed.contains(section.id) && (section.group != nil || sections.count > 1)
    }

    private func toggle(_ section: TabSection) {
        var next = collapsed
        if next.contains(section.id) { next.remove(section.id) } else { next.insert(section.id) }
        setCollapsed(next)
    }

    private func setCollapsed(_ next: Set<String>) {
        withAnimation(.snappy(duration: 0.25)) { collapsed = next }
        UserDefaults.standard.set(Array(next), forKey: Self.collapsedKey(pairing.id))
    }

    private static func collapsedKey(_ macId: UUID) -> String { "collapsedSections.\(macId.uuidString)" }

    private static func loadCollapsed(for macId: UUID) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: collapsedKey(macId)) ?? [])
    }

    /// Ungrouped tabs first, then each group in the Mac's order; tab order within each is kept.
    private var sections: [TabSection] {
        let known = Set(connection.groups.map(\.id))
        var result: [TabSection] = []
        let ungrouped = connection.tabs.filter { $0.groupId == nil || !known.contains($0.groupId!) }
        if !ungrouped.isEmpty { result.append(TabSection(id: "ungrouped", group: nil, tabs: ungrouped)) }
        for group in connection.groups {
            let tabs = connection.tabs.filter { $0.groupId == group.id }
            if !tabs.isEmpty { result.append(TabSection(id: group.id.uuidString, group: group, tabs: tabs)) }
        }
        return result
    }
}

extension View {
    /// Asks before closing a tab: it ends the shell and whatever is running in it.
    func closeTabConfirmation(_ tab: Binding<RemoteTab?>, onClose: @escaping (RemoteTab) -> Void) -> some View {
        confirmationDialog(
            "Close \u{201C}\(tab.wrappedValue?.name ?? "")\u{201D}?",
            isPresented: Binding(get: { tab.wrappedValue != nil }, set: { if !$0 { tab.wrappedValue = nil } }),
            titleVisibility: .visible,
            presenting: tab.wrappedValue
        ) { item in
            Button("Close Tab", role: .destructive) { onClose(item) }
        } message: { item in
            Text(item.status == "working"
                 ? "Claude is still working in it. Closing ends the tab's shell and everything running in it, as on the Mac."
                 : "Closing ends the tab's shell and everything running in it, as on the Mac.")
        }
    }
}

/// A section header that collapses and expands its tabs. While collapsed it counts the
/// tabs, and the ones waiting for an answer or working, so nothing urgent is hidden.
private struct SectionHeader: View {
    var section: TabSection
    var isCollapsed: Bool
    var onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                    .foregroundStyle(.secondary)
                if let group = section.group {
                    Circle()
                        .fill(group.swiftUIColor)
                        .frame(width: 10, height: 10)
                    Text(group.name)
                    if group.usesSeparateLogin {
                        Image(systemName: "person.crop.circle")
                            .accessibilityLabel("Separate Claude login")
                    }
                } else {
                    Text("Tabs")
                }
                Spacer(minLength: 8)
                if isCollapsed { summary }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(isCollapsed ? "Shows the tabs" : "Hides the tabs")
    }

    @ViewBuilder private var summary: some View {
        let waiting = section.tabs.filter { $0.hasStarted && $0.status == "waitingForInput" }.count
        let working = section.tabs.filter { $0.hasStarted && $0.status == "working" }.count
        HStack(spacing: 8) {
            if waiting > 0 {
                Label("\(waiting)", systemImage: "exclamationmark.bubble.fill")
                    .foregroundStyle(.orange)
                    .accessibilityLabel("\(waiting) waiting")
            }
            if working > 0 {
                Label("\(working)", systemImage: "ellipsis")
                    .foregroundStyle(.blue)
                    .accessibilityLabel("\(working) working")
            }
            Text(section.tabs.count == 1 ? "1 tab" : "\(section.tabs.count) tabs")
                .foregroundStyle(.secondary)
        }
        .font(.caption.weight(.semibold))
        .labelStyle(.titleAndIcon)
    }
}

/// Status, retry, unlock, re-pair and wake actions while not connected.
struct ConnectionStatusSection: View {
    var connection: MacConnection
    var pairing: Pairing
    @Binding var showRepair: Bool

    var body: some View {
        switch connection.phase {
        case .ready:
            EmptyView()
        case .connecting, .authenticating:
            Section {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(connection.phase.label)
                        .foregroundStyle(.secondary)
                }
            }
        case .waiting(let until):
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let left = max(0, Int(until.timeIntervalSince(context.date).rounded(.up)))
                        Label("Can't reach the Mac. Retrying in \(left) s", systemImage: "wifi.exclamationmark")
                    }
                    if let error = connection.lastError {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Button("Retry Now", systemImage: "arrow.clockwise") { connection.reconnectNow() }
                WakeMacButton(pairing: pairing)
            }
        case .idle:
            Section {
                Button("Connect", systemImage: "bolt.horizontal") { connection.reconnectNow() }
            }
        case .locked:
            Section {
                Label("Locked", systemImage: "lock.fill")
                Button("Unlock", systemImage: "faceid") {
                    Task {
                        if await BiometricGate.shared.unlock() {
                            ConnectionManager.shared.reconnectLocked()
                        }
                    }
                }
            }
        case .revoked:
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Label("This iPhone's pairing was removed on the Mac", systemImage: "xmark.shield")
                        .foregroundStyle(.red)
                    Text("Make a new pairing code on the Mac (or run `notchy pair` over SSH), then pair again.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button("Pair Again", systemImage: "qrcode.viewfinder") { showRepair = true }
            }
        case .failed(let reason):
            Section {
                Label(reason, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                Button("Try Again", systemImage: "arrow.clockwise") { connection.reconnectNow() }
                Button("Pair Again", systemImage: "qrcode.viewfinder") { showRepair = true }
            }
        }
    }
}

/// POSTs to the wake relay, when one is set up for this Mac.
struct WakeMacButton: View {
    var pairing: Pairing
    @State private var isWaking = false
    @State private var result: String?

    var body: some View {
        if pairing.hasWakeRelay {
            Button {
                wake()
            } label: {
                HStack {
                    Label("Wake Mac", systemImage: "power")
                    Spacer()
                    if isWaking { ProgressView() }
                }
            }
            .disabled(isWaking)
            if let result {
                Text(result)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func wake() {
        guard let url = pairing.wakeRelayURL, let secret = pairing.wakeRelaySecret else { return }
        isWaking = true
        result = nil
        Task {
            do {
                result = try await WakeRelay.wake(relayURL: url, secret: secret)
            } catch {
                result = "Couldn't reach the relay: \(error.localizedDescription)"
            }
            isWaking = false
        }
    }
}

/// One tab: status, name, last line.
struct TabRow: View {
    var tab: RemoteTab
    var canStart: Bool
    var onStart: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            StatusIcon(tab: tab)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(tab.name)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    if tab.hasUnseenUpdate {
                        Circle().fill(.blue).frame(width: 7, height: 7)
                            .accessibilityLabel("Unseen update")
                    }
                    if tab.isSelected {
                        Image(systemName: "macwindow")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Selected on the Mac")
                    }
                    if tab.controller != "mac" {
                        Image(systemName: "iphone")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Sized by a phone")
                    }
                }
                if !tab.lastLine.isEmpty {
                    Text(tab.lastLine)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if !tab.hasStarted {
                    Text(tab.path)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
            Spacer(minLength: 4)
            trailing
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private var trailing: some View {
        if !tab.hasStarted {
            Button("Start", action: onStart)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!canStart)
        } else {
            switch tab.status {
            case "working":
                if let started = tab.workingStartedAt {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(formatElapsed(context.date.timeIntervalSince1970 - started))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            case "waitingForInput":
                Text("Waiting")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.orange, in: Capsule())
                    .foregroundStyle(.black)
            case "interrupted":
                Text("Interrupted")
                    .font(.caption)
                    .foregroundStyle(.yellow)
            case "taskCompleted":
                Text("Done")
                    .font(.caption)
                    .foregroundStyle(.green)
            default:
                EmptyView()
            }
        }
    }
}

struct StatusIcon: View {
    var tab: RemoteTab

    var body: some View {
        if !tab.hasStarted {
            Image(systemName: "moon.zzz")
                .foregroundStyle(.secondary)
        } else {
            switch tab.status {
            case "working":
                ProgressView()
                    .controlSize(.small)
            case "waitingForInput":
                Image(systemName: "exclamationmark.bubble.fill")
                    .foregroundStyle(.orange)
            case "interrupted":
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
            case "taskCompleted":
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            default:
                Image(systemName: "circle")
                    .foregroundStyle(.secondary)
            }
        }
    }
}
