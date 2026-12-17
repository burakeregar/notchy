import SwiftUI

private struct TabWidthsKey: PreferenceKey {
    static var defaultValue: [UUID: CGFloat] = [:]
    static func reduce(value: inout [UUID: CGFloat], nextValue: () -> [UUID: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

extension TabGroupColor {
    /// Light enough to carry dark text on the chip and to read as a tint on the dark tab bar.
    var color: Color {
        switch self {
        case .blue: return Color(red: 0.54, green: 0.71, blue: 0.97)
        case .purple: return Color(red: 0.77, green: 0.54, blue: 0.98)
        case .pink: return Color(red: 1.00, green: 0.55, blue: 0.80)
        case .red: return Color(red: 0.95, green: 0.55, blue: 0.51)
        case .orange: return Color(red: 0.99, green: 0.68, blue: 0.44)
        case .yellow: return Color(red: 0.99, green: 0.84, blue: 0.39)
        case .cyan: return Color(red: 0.47, green: 0.85, blue: 0.93)
        }
    }
}

/// A group change that restarts running terminals, waiting for the user's OK.
private struct PendingRestart {
    let title: String
    let message: String
    let confirmLabel: String
    let perform: () -> Void
}

struct SessionTabBar: View {
    @Bindable var sessionStore: SessionStore

    private static let spacing: CGFloat = 2
    private static let coordinateSpace = "SessionTabBar"

    @State private var tabWidths: [UUID: CGFloat] = [:]
    @State private var draggingId: UUID?
    /// Layout x of the dragged tab when the drag began, measured within its run of tabs.
    @State private var dragStartMinX: CGFloat = 0
    @State private var dragTranslation: CGFloat = 0

    @State private var newGroupName = ""
    @State private var renamingGroup: TabGroup?
    @State private var renameGroupText = ""
    @State private var pendingRestart: PendingRestart?

    // MARK: - Layout

    /// The tabs of a group (nil: the ungrouped tabs) that are on screen. A collapsed
    /// group shows none, not even the selected one; its chip is outlined instead.
    private func visibleSessions(in group: TabGroup?) -> [TerminalSession] {
        if let group, group.isCollapsed { return [] }
        return sessionStore.sessions(inGroup: group?.id)
    }

    /// The run of tabs `id` can be dragged within: the visible tabs of its own group.
    /// Reordering never crosses a group boundary; changing group is a menu action,
    /// because it can restart the tab under another Claude login.
    private func runIds(containing id: UUID) -> [UUID] {
        guard let session = sessionStore.sessions.first(where: { $0.id == id }) else { return [] }
        return visibleSessions(in: sessionStore.group(withId: session.groupId)).map(\.id)
    }

    /// Layout x of the tab at `index` in `ids`, relative to the start of its run.
    private func minX(of index: Int, in ids: [UUID]) -> CGFloat {
        ids.prefix(index).reduce(0) { $0 + (tabWidths[$1] ?? 0) + Self.spacing }
    }

    /// How far the dragged tab is drawn from its layout slot, so it stays under the cursor.
    private func offset(for id: UUID) -> CGFloat {
        guard id == draggingId else { return 0 }
        let ids = runIds(containing: id)
        guard let index = ids.firstIndex(of: id) else { return 0 }
        return dragStartMinX + dragTranslation - minX(of: index, in: ids)
    }

    private func dragGesture(for id: UUID) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.coordinateSpace))
            .onChanged { value in
                let ids = runIds(containing: id)
                guard let index = ids.firstIndex(of: id) else { return }
                if draggingId != id {
                    draggingId = id
                    dragStartMinX = minX(of: index, in: ids)
                }
                dragTranslation = value.translation.width

                // Pick the slot whose position is closest to where the tab is drawn.
                let width = tabWidths[id] ?? 0
                let center = dragStartMinX + dragTranslation + width / 2
                let others = ids.filter { $0 != id }
                var best = 0
                var bestDistance = CGFloat.infinity
                for slot in 0...others.count {
                    let distance = abs(minX(of: slot, in: others) + width / 2 - center)
                    if distance < bestDistance {
                        bestDistance = distance
                        best = slot
                    }
                }
                if index != best {
                    // The run is contiguous in the store, so its first tab's index turns
                    // a slot within the run into a position in the whole tab list.
                    let all = sessionStore.sessions.map(\.id)
                    guard let runStart = ids.compactMap({ all.firstIndex(of: $0) }).min() else { return }
                    withAnimation(.easeInOut(duration: 0.15)) {
                        sessionStore.moveSession(id, to: runStart + best, persist: false)
                    }
                }
            }
            .onEnded { _ in
                withAnimation(.easeOut(duration: 0.15)) {
                    draggingId = nil
                    dragTranslation = 0
                }
                sessionStore.persistSessionOrder()
            }
    }

    private var isShowingDialog: Bool {
        sessionStore.newGroupRequest != nil || renamingGroup != nil || pendingRestart != nil
    }

    var body: some View {
        // Tabs at their natural width when they fit; otherwise scroll the tab row
        // horizontally instead of letting its width force the whole panel (and
        // the terminal) wider than the screen.
        ScrollViewReader { proxy in
            ViewThatFits(in: .horizontal) {
                tabRow
                ScrollView(.horizontal, showsIndicators: false) {
                    tabRow
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .onAppear { scrollToActive(proxy, animated: false) }
            .onChange(of: sessionStore.activeSessionId) { scrollToActive(proxy, animated: true) }
        }
        .alert(
            "New Tab Group",
            isPresented: Binding(
                get: { sessionStore.newGroupRequest != nil },
                set: { if !$0 { sessionStore.newGroupRequest = nil } }
            ),
            presenting: sessionStore.newGroupRequest
        ) { request in
            TextField("Group name", text: $newGroupName)
            Button("Separate Claude Login") { createGroup(for: request, separateLogin: true) }
            Button("Default Claude Login") { createGroup(for: request, separateLogin: false) }
            Button("Cancel", role: .cancel) {}
        } message: { request in
            Text(newGroupMessage(for: request))
        }
        .alert(
            "Rename Group",
            isPresented: Binding(get: { renamingGroup != nil }, set: { if !$0 { renamingGroup = nil } }),
            presenting: renamingGroup
        ) { group in
            TextField("Group name", text: $renameGroupText)
            Button("Rename") { sessionStore.renameGroup(group.id, to: renameGroupText) }
            Button("Cancel", role: .cancel) {}
        }
        .alert(
            pendingRestart?.title ?? "",
            isPresented: Binding(get: { pendingRestart != nil }, set: { if !$0 { pendingRestart = nil } }),
            presenting: pendingRestart
        ) { pending in
            Button(pending.confirmLabel, role: .destructive) { pending.perform() }
            Button("Cancel", role: .cancel) {}
        } message: { pending in
            Text(pending.message)
        }
        // Keeps the panel from hiding while one of the dialogs above has the focus.
        .onChange(of: isShowingDialog) {
            sessionStore.isShowingDialog = isShowingDialog
        }
        .onChange(of: sessionStore.newGroupRequest != nil) {
            if sessionStore.newGroupRequest != nil { newGroupName = "" }
        }
    }

    private func scrollToActive(_ proxy: ScrollViewProxy, animated: Bool) {
        guard let session = sessionStore.activeSession else { return }
        // A tab in a collapsed group isn't in the row; its group's chip stands in for it.
        let group = sessionStore.group(withId: session.groupId)
        let id = group.map { $0.isCollapsed ? $0.id : session.id } ?? session.id
        if animated {
            withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(id) }
        } else {
            proxy.scrollTo(id)
        }
    }

    private var tabRow: some View {
        HStack(spacing: Self.spacing) {
            ForEach(visibleSessions(in: nil)) { session in
                tabItem(for: session)
            }
            ForEach(sessionStore.groups) { group in
                groupRun(for: group)
            }
        }
        .coordinateSpace(name: Self.coordinateSpace)
        .onPreferenceChange(TabWidthsKey.self) { tabWidths = $0 }
        .fixedSize(horizontal: true, vertical: false)
    }

    /// A group's chip followed by its tabs, on a shared tint in the group's color.
    private func groupRun(for group: TabGroup) -> some View {
        let members = sessionStore.sessions(inGroup: group.id)
        return HStack(spacing: Self.spacing) {
            TabGroupChip(
                group: group,
                sessions: members,
                containsActive: members.contains { $0.id == sessionStore.activeSessionId },
                onToggleCollapsed: {
                    withAnimation(.easeInOut(duration: 0.15)) { sessionStore.toggleGroupCollapsed(group.id) }
                },
                onNewTab: { sessionStore.createQuickSession(inGroup: group.id) },
                onRename: {
                    renameGroupText = group.name
                    renamingGroup = group
                },
                onSetColor: { sessionStore.setGroupColor(group.id, to: $0) },
                onToggleSeparateLogin: { requestSeparateLogin(!group.usesSeparateLogin, for: group) },
                onUngroup: { requestUngroup(group) }
            )
            ForEach(visibleSessions(in: group)) { session in
                tabItem(for: session)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(group.color.color.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(group.color.color.opacity(0.45), lineWidth: 1)
                .allowsHitTesting(false)
        )
        .padding(.leading, 4)
    }

    private func tabItem(for session: TerminalSession) -> some View {
        tab(for: session)
            .background(GeometryReader { proxy in
                Color.clear.preference(key: TabWidthsKey.self, value: [session.id: proxy.size.width])
            })
            .offset(x: offset(for: session.id))
            .zIndex(session.id == draggingId ? 1 : 0)
            .gesture(dragGesture(for: session.id))
            .id(session.id)
    }

    private func tab(for session: TerminalSession) -> some View {
        // Re-evaluated every minute so the green "used in the last 24h" tint expires on time.
        TimelineView(.everyMinute) { context in
                SessionTab(
                    session: session,
                    isActive: session.id == sessionStore.activeSessionId,
                    recentlyUsed: SessionStore.isRecentlyUsed(session, now: context.date),
                    terminalActive: session.hasStarted && sessionStore.activeXcodeProjects.contains(session.projectName),
                    terminalStatus: session.terminalStatus,
                    hasUnseenUpdate: session.hasUnseenUpdate,
                    foregroundOpacity: sessionStore.isWindowFocused ? 1.0 : 0.6,
                    groups: sessionStore.groups,
                    onSelect: { sessionStore.selectSession(session.id) },
                    onClose: { sessionStore.closeSession(session.id) },
                    onRename: { newName in
                        sessionStore.renameSession(session.id, to: newName)
                    },
                    onMoveToGroup: { groupId in requestMove(session, to: groupId) },
                    onNewGroup: { sessionStore.newGroupRequest = NewGroupRequest(sessionId: session.id) }
                )
        }
    }

    // MARK: - Group actions

    private func newGroupMessage(for request: NewGroupRequest) -> String {
        var message = "A separate login gives this group's tabs their own Claude Code account. Settings, MCP servers, trusted folders, skills, plugins and conversation history stay shared with your main one."
        if let id = request.sessionId, TerminalManager.shared.hasTerminal(for: id) {
            message += "\n\nChoosing a separate login restarts this tab's terminal."
        }
        return message
    }

    private func createGroup(for request: NewGroupRequest, separateLogin: Bool) {
        let groupId = sessionStore.createGroup(name: newGroupName, separateLogin: separateLogin, adding: request.sessionId)
        if request.sessionId == nil {
            // An empty group has nowhere to sign in from; give it a first tab.
            sessionStore.createQuickSession(inGroup: groupId)
        }
    }

    /// Runs `perform` right away when no running terminal is affected, otherwise asks first.
    private func confirmRestart(of count: Int, title: String, reason: String, confirmLabel: String, perform: @escaping () -> Void) {
        guard count > 0 else {
            perform()
            return
        }
        let what = count == 1 ? "1 running terminal restarts" : "\(count) running terminals restart"
        pendingRestart = PendingRestart(
            title: title,
            message: "\(reason), so \(what). Anything running there is stopped.",
            confirmLabel: confirmLabel,
            perform: perform
        )
    }

    private func requestMove(_ session: TerminalSession, to groupId: UUID?) {
        let destination = sessionStore.group(withId: groupId)?.name
        confirmRestart(
            of: sessionStore.restartsNeeded(movingSession: session.id, toGroup: groupId),
            title: destination.map { "Move “\(session.projectName)” to \($0)?" } ?? "Remove “\(session.projectName)” from its group?",
            reason: "The tab changes to another Claude login",
            confirmLabel: "Move and Restart"
        ) {
            sessionStore.moveSession(session.id, toGroup: groupId)
        }
    }

    private func requestSeparateLogin(_ separate: Bool, for group: TabGroup) {
        confirmRestart(
            of: sessionStore.runningTerminalCount(inGroup: group.id),
            title: separate ? "Give “\(group.name)” its own Claude login?" : "Use the default Claude login for “\(group.name)”?",
            reason: "The group's tabs change to another Claude login",
            confirmLabel: "Switch and Restart"
        ) {
            sessionStore.setGroupUsesSeparateLogin(group.id, separate)
        }
    }

    private func requestUngroup(_ group: TabGroup) {
        confirmRestart(
            of: group.claudeConfigDir == nil ? 0 : sessionStore.runningTerminalCount(inGroup: group.id),
            title: "Ungroup “\(group.name)”?",
            reason: "Its tabs go back to the default Claude login",
            confirmLabel: "Ungroup and Restart"
        ) {
            sessionStore.removeGroup(group.id)
        }
    }
}

/// The colored label in front of a group's tabs. Click to collapse or expand the
/// group; right-click for the group's actions, including its Claude login.
private struct TabGroupChip: View {
    let group: TabGroup
    /// The group's tabs; while the group is collapsed, the chip sums up their state.
    let sessions: [TerminalSession]
    /// The selected tab is in this group; outlines the chip while the group is collapsed.
    let containsActive: Bool
    let onToggleCollapsed: () -> Void
    let onNewTab: () -> Void
    let onRename: () -> Void
    let onSetColor: (TabGroupColor) -> Void
    let onToggleSeparateLogin: () -> Void
    let onUngroup: () -> Void

    @State private var isHovering = false

    private static let ink = Color.black.opacity(0.8)

    private var helpText: String {
        let login: String
        if let dir = group.claudeConfigDir {
            login = "Own Claude login (" + (dir as NSString).abbreviatingWithTildeInPath + ")"
        } else {
            login = "Default Claude login"
        }
        return login + ". Click to " + (group.isCollapsed ? "expand" : "collapse") + ", right-click for more."
    }

    /// The most urgent state among the collapsed tabs.
    @ViewBuilder
    private var hiddenStatus: some View {
        if sessions.contains(where: { $0.terminalStatus == .waitingForInput }) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 8, weight: .bold))
        } else if sessions.contains(where: { $0.terminalStatus == .working }) {
            TabSpinnerView(color: Self.ink)
                .frame(width: 8, height: 8)
        } else if sessions.contains(where: { $0.hasUnseenUpdate }) {
            Circle()
                .fill(Color(nsColor: .systemBlue))
                .overlay(Circle().strokeBorder(Color.white.opacity(0.9), lineWidth: 1))
                .frame(width: 7, height: 7)
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            if group.usesSeparateLogin {
                Image(systemName: "person.crop.circle.fill")
                    .font(.system(size: 9, weight: .semibold))
            }
            Text(group.name)
                .font(.system(size: 10, weight: .bold))
                .lineLimit(1)
            if group.isCollapsed {
                Text("\(sessions.count)")
                    .font(.system(size: 9, weight: .semibold))
                    .opacity(0.65)
                hiddenStatus
            }
        }
        .foregroundColor(Self.ink)
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(group.color.color.opacity(isHovering ? 1.0 : 0.9))
        )
        .overlay {
            if group.isCollapsed && containsActive {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color.white, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 6))
        .onHover { isHovering = $0 }
        .onTapGesture(perform: onToggleCollapsed)
        .help(helpText)
        .contextMenu {
            Button("New Tab in Group", action: onNewTab)
            Button(group.isCollapsed ? "Expand Group" : "Collapse Group", action: onToggleCollapsed)

            Divider()

            Button("Rename Group…", action: onRename)
            Menu("Color") {
                ForEach(TabGroupColor.allCases) { color in
                    Button {
                        onSetColor(color)
                    } label: {
                        if color == group.color {
                            Label(color.displayName, systemImage: "checkmark")
                        } else {
                            Text(color.displayName)
                        }
                    }
                }
            }

            Divider()

            Button(group.usesSeparateLogin ? "Use Default Claude Login" : "Use Separate Claude Login", action: onToggleSeparateLogin)
            if let dir = group.claudeConfigDir {
                Button("Show Claude Config Folder") {
                    ClaudeProfiles.prepare(dir)
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: dir)
                }
            }

            Divider()

            Button("Ungroup", role: .destructive, action: onUngroup)
        }
    }
}

struct SessionTab: View {
    let session: TerminalSession
    let isActive: Bool
    /// Used (typed into) within the last 24 hours; drawn with a green tint.
    var recentlyUsed: Bool = false
    let terminalActive: Bool
    var terminalStatus: TerminalStatus = .idle
    /// Claude finished here while the user was on another tab; shown as a blue dot until selected.
    var hasUnseenUpdate: Bool = false
    var foregroundOpacity: Double = 1.0
    /// All tab groups, for the "Move to Group" menu.
    var groups: [TabGroup] = []
    let onSelect: () -> Void
    let onClose: () -> Void
    let onRename: (String) -> Void
    /// Move the tab to the group with this id; nil takes it out of its group.
    var onMoveToGroup: (UUID?) -> Void = { _ in }
    var onNewGroup: () -> Void = {}

    @State private var isHovering = false
    @State private var showRenameDialog = false
    @State private var renameText = ""
    @State private var latestCheckpoint: Checkpoint?
    @State private var showRestoreConfirmation = false

    private var name: String { session.projectName }

    private var lastUsedDescription: String {
        guard let last = session.lastUsedAt else { return "Not used yet" }
        return "Last used " + last.formatted(.relative(presentation: .named))
    }

    private func refreshLatestCheckpoint() {
        guard let dir = session.projectPath else { return }
        let projectDir = (dir as NSString).deletingLastPathComponent
        CheckpointManager.shared.checkpoints(for: session.projectName, in: projectDir) { checkpoints in
            latestCheckpoint = checkpoints.first
        }
    }

    @ViewBuilder
    private var statusIndicator: some View {
        switch terminalStatus {
        case .working:
            TabSpinnerView()
                .frame(width: 8, height: 8)
        case .waitingForInput:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 8, weight: .bold))
                .foregroundColor(.yellow)
        case .taskCompleted:
            Image(systemName: "checkmark")
                .font(.system(size: 8, weight: .bold))
                .foregroundColor(.green)
        case .idle, .interrupted:
            Circle()
                .fill(hasUnseenUpdate && !isActive ? Color(nsColor: .systemBlue) : Color.gray.opacity(0.4))
                .frame(width: 6, height: 6)
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            statusIndicator

            ZStack {
                // Hidden semibold text prevents tab width change on selection
                Text(name)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .opacity(0)

                Text(name)
                    .font(.system(size: 11, weight: isActive ? .semibold : .regular))
                    .lineLimit(1)
                    .foregroundColor(.white.opacity(foregroundOpacity))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(recentlyUsed
                    ? Color.green.opacity(isHovering ? 0.24 : 0.18)
                    : isActive ? Color.accentColor.opacity(0.15)
                    : isHovering ? Color.white.opacity(0.05) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                // Drawn inside the tab's bounds so the thicker line isn't clipped by the tab row.
                .strokeBorder(isActive ? Color.accentColor.opacity(0.9) : Color.clear, lineWidth: 2)
        )
        .onHover { hovering in
            isHovering = hovering
            if hovering {
                NSCursor.arrow.push()
            } else {
                NSCursor.pop()
            }
        }
        .onTapGesture(perform: onSelect)
        .help(lastUsedDescription)
        .overlay(MiddleClickView { onClose() })
        .contextMenu {
//            Button("Save Checkpoint") {
//                SessionStore.shared.createCheckpointForActiveSession()
//            }
//            .disabled(session.projectPath == nil)
//
//            if latestCheckpoint != nil {
//                Button("Restore Last Checkpoint") {
//                    showRestoreConfirmation = true
//                }
//            }
//
//            Divider()
        
//            Button("Refresh") {
//                SessionStore.shared.restartSession(session.id)
//            }

            Button("Rename Tab") {
                renameText = name
                showRenameDialog = true
            }

            Menu("Move to Group") {
                ForEach(groups) { group in
                    Button {
                        onMoveToGroup(group.id)
                    } label: {
                        if group.id == session.groupId {
                            Label(group.name, systemImage: "checkmark")
                        } else {
                            Text(group.name)
                        }
                    }
                    .disabled(group.id == session.groupId)
                }
                if session.groupId != nil {
                    Divider()
                    Button("Remove from Group") { onMoveToGroup(nil) }
                }
                if !groups.isEmpty {
                    Divider()
                }
                Button("New Group…", action: onNewGroup)
            }

            Button("Close", role: .destructive) {
                onClose()
            }
        }
        .onAppear {
            refreshLatestCheckpoint()
        }
        .onChange(of: isHovering) {
            if isHovering {
                refreshLatestCheckpoint()
            }
        }
        .alert("Restore Last Checkpoint", isPresented: $showRestoreConfirmation) {
            Button("Restore", role: .destructive) {
                if let checkpoint = latestCheckpoint {
                    SessionStore.shared.restoreCheckpoint(checkpoint, for: session.id)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will overwrite your current working directory with the checkpoint. Are you sure?")
        }
        .alert("Rename Tab", isPresented: $showRenameDialog) {
            TextField("Tab name", text: $renameText)
            Button("Rename") {
                if !renameText.isEmpty {
                    onRename(renameText)
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: showRenameDialog) {
            SessionStore.shared.isShowingDialog = showRenameDialog || showRestoreConfirmation
        }
        .onChange(of: showRestoreConfirmation) {
            SessionStore.shared.isShowingDialog = showRenameDialog || showRestoreConfirmation
        }
    }
}

private struct MiddleClickView: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> MiddleClickNSView {
        let view = MiddleClickNSView()
        view.action = action
        return view
    }

    func updateNSView(_ nsView: MiddleClickNSView, context: Context) {
        nsView.action = action
    }
}

private class MiddleClickNSView: NSView {
    var action: (() -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Only claim hits during middle-click so left clicks pass through to SwiftUI
        guard let event = NSApp.currentEvent, event.type == .otherMouseDown || event.type == .otherMouseUp else {
            return nil
        }
        return super.hitTest(point)
    }

    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2 {
            action?()
        } else {
            super.otherMouseUp(with: event)
        }
    }
}

struct TabSpinnerView: View {
    var color: Color = .white
    @State private var isAnimating = false

    var body: some View {
        Circle()
            .trim(from: 0.05, to: 0.8)
            .stroke(color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            .rotationEffect(.degrees(isAnimating ? 360 : 0))
            .animation(.linear(duration: 0.8).repeatForever(autoreverses: false), value: isAnimating)
            .onAppear { isAnimating = true }
    }
}

