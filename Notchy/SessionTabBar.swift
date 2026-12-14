import SwiftUI

private struct TabWidthsKey: PreferenceKey {
    static var defaultValue: [UUID: CGFloat] = [:]
    static func reduce(value: inout [UUID: CGFloat], nextValue: () -> [UUID: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

struct SessionTabBar: View {
    @Bindable var sessionStore: SessionStore

    private static let spacing: CGFloat = 2
    private static let coordinateSpace = "SessionTabBar"

    @State private var tabWidths: [UUID: CGFloat] = [:]
    @State private var draggingId: UUID?
    /// Layout x of the dragged tab when the drag began.
    @State private var dragStartMinX: CGFloat = 0
    @State private var dragTranslation: CGFloat = 0

    /// Layout x of the tab at `index` in `ids`, derived from measured widths.
    private func minX(of index: Int, in ids: [UUID]) -> CGFloat {
        ids.prefix(index).reduce(0) { $0 + (tabWidths[$1] ?? 0) + Self.spacing }
    }

    /// How far the dragged tab is drawn from its layout slot, so it stays under the cursor.
    private func offset(for id: UUID) -> CGFloat {
        guard id == draggingId else { return 0 }
        let ids = sessionStore.sessions.map(\.id)
        guard let index = ids.firstIndex(of: id) else { return 0 }
        return dragStartMinX + dragTranslation - minX(of: index, in: ids)
    }

    private func dragGesture(for id: UUID) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.coordinateSpace))
            .onChanged { value in
                let ids = sessionStore.sessions.map(\.id)
                if draggingId != id {
                    guard let index = ids.firstIndex(of: id) else { return }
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
                if ids.firstIndex(of: id) != best {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        sessionStore.moveSession(id, to: best, persist: false)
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
    }

    private func scrollToActive(_ proxy: ScrollViewProxy, animated: Bool) {
        guard let id = sessionStore.activeSessionId else { return }
        if animated {
            withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(id) }
        } else {
            proxy.scrollTo(id)
        }
    }

    private var tabRow: some View {
        HStack(spacing: Self.spacing) {
            ForEach(sessionStore.sessions) { session in
                tab(for: session)
                    .background(GeometryReader { proxy in
                        Color.clear.preference(key: TabWidthsKey.self, value: [session.id: proxy.size.width])
                    })
                    .offset(x: offset(for: session.id))
                    .zIndex(session.id == draggingId ? 1 : 0)
                    .gesture(dragGesture(for: session.id))
                    .id(session.id)
            }
        }
        .coordinateSpace(name: Self.coordinateSpace)
        .onPreferenceChange(TabWidthsKey.self) { tabWidths = $0 }
        .fixedSize(horizontal: true, vertical: false)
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
                    onSelect: { sessionStore.selectSession(session.id) },
                    onClose: { sessionStore.closeSession(session.id) },
                    onRename: { newName in
                        sessionStore.renameSession(session.id, to: newName)
                    }
                )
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
    let onSelect: () -> Void
    let onClose: () -> Void
    let onRename: (String) -> Void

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
    @State private var isAnimating = false

    var body: some View {
        Circle()
            .trim(from: 0.05, to: 0.8)
            .stroke(Color.white, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            .rotationEffect(.degrees(isAnimating ? 360 : 0))
            .animation(.linear(duration: 0.8).repeatForever(autoreverses: false), value: isAnimating)
            .onAppear { isAnimating = true }
    }
}

