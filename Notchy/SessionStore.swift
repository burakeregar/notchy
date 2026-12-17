import AppKit
import AVFoundation
import SwiftUI

extension Notification.Name {
    static let NotchyHidePanel = Notification.Name("NotchyHidePanel")
    static let NotchyExpandPanel = Notification.Name("NotchyExpandPanel")
    static let NotchyNotchStatusChanged = Notification.Name("NotchyNotchStatusChanged")

}

/// Asks the tab bar to show the "New Tab Group" dialog.
struct NewGroupRequest {
    /// The tab to put into the new group, or nil for an empty group.
    var sessionId: UUID?
}

@Observable
class SessionStore {
    static let shared = SessionStore()

    var sessions: [TerminalSession] = []
    /// Tab groups in tab bar order. `sessions` is kept ordered to match: ungrouped
    /// tabs first, then each group's tabs together (see `normalizeSessionOrder`).
    var groups: [TabGroup] = []
    /// Set to have the tab bar ask for a new group's name and login.
    var newGroupRequest: NewGroupRequest?
    var activeSessionId: UUID? {
        didSet {
            // Whatever the newly selected tab finished while it was in the background is now seen.
            if let index = sessions.firstIndex(where: { $0.id == activeSessionId }),
               sessions[index].hasUnseenUpdate {
                sessions[index].hasUnseenUpdate = false
            }
        }
    }
    var isPinned: Bool = {
        if UserDefaults.standard.object(forKey: "isPinned") == nil { return true }
        return UserDefaults.standard.bool(forKey: "isPinned")
    }() {
        didSet {
            UserDefaults.standard.set(isPinned, forKey: "isPinned")
            updatePollingTimer()
        }
    }
    var isTerminalExpanded = true
    var isWindowFocused = true
    var isShowingDialog = false
    var hasCompletedInitialDetection = false

    /// The most recent checkpoint for the active session, used to show the undo button
    var lastCheckpoint: Checkpoint?
    /// Project name associated with lastCheckpoint
    var lastCheckpointProjectName: String?
    /// Project directory associated with lastCheckpoint
    var lastCheckpointProjectDir: String?

    /// Non-nil while a checkpoint operation is in progress (e.g. "Taking checkpoint…", "Restoring checkpoint…")
    var checkpointStatus: String?

    /// Projects the user explicitly closed.
    /// Value is `false` while the project is still open in Xcode (suppress recreation),
    /// flips to `true` once we observe the project absent — next detection will recreate the tab.
    private var dismissedProjects: [String: Bool] = [:]

    /// Activity token to prevent macOS idle sleep while Claude is working
    private var sleepActivity: NSObjectProtocol?

    /// Sound playback
    private var audioPlayer: AVAudioPlayer?
    private var lastSoundPlayedAt: Date = .distantPast

    /// Timer that periodically checks for new Xcode projects while pinned
    private var pollingTimer: Timer?
    private static let pollingInterval: TimeInterval = 5

    /// Timer that keeps each tab's `claudeSession` current
    private var claudeSessionTimer: Timer?
    private static let claudeSessionInterval: TimeInterval = 5

    var activeSession: TerminalSession? {
        sessions.first { $0.id == activeSessionId }
    }

    /// Currently open Xcode project names (refreshed on each scan)
    var activeXcodeProjects: Set<String> = []

    /// The status color for the notch (matches tab bar colors)
    var notchStatusColor: NSColor {
        guard let session = activeSession else { return .systemGreen }
        switch session.terminalStatus {
        case .waitingForInput: return .systemRed
        case .working: return .systemYellow
        case .idle, .interrupted, .taskCompleted: return .systemGreen
        }
    }

    private static let sessionsKey = "persistedSessions"
    private static let groupsKey = "persistedTabGroups"
    private static let activeSessionKey = "activeSessionId"

    init() {
        restoreSessions()
        updatePollingTimer()
        claudeSessionTimer = Timer.scheduledTimer(withTimeInterval: Self.claudeSessionInterval, repeats: true) { [weak self] _ in
            self?.updateClaudeSessions()
        }
    }

    // MARK: - Session Persistence

    private func restoreSessions() {
        if let data = UserDefaults.standard.data(forKey: Self.groupsKey),
           let persisted = try? JSONDecoder().decode([TabGroup].self, from: data) {
            groups = persisted
        }
        guard let data = UserDefaults.standard.data(forKey: Self.sessionsKey),
              let persisted = try? JSONDecoder().decode([PersistedSession].self, from: data),
              !persisted.isEmpty else { return }
        sessions = persisted.map { TerminalSession(persisted: $0) }
        normalizeSessionOrder()
        if let savedId = UserDefaults.standard.string(forKey: Self.activeSessionKey),
           let uuid = UUID(uuidString: savedId),
           sessions.contains(where: { $0.id == uuid }) {
            activeSessionId = uuid
        } else {
            activeSessionId = sessions.first?.id
        }
        // Mark all restored sessions as started so terminals launch immediately
        for i in sessions.indices {
            sessions[i].hasStarted = true
            sessions[i].hasBeenSelected = true
        }
    }

    private func persistSessions() {
        let persisted = sessions.map { PersistedSession(id: $0.id, projectName: $0.projectName, projectPath: $0.projectPath, workingDirectory: $0.workingDirectory, lastUsedAt: $0.lastUsedAt, groupId: $0.groupId, claudeSession: $0.claudeSession) }
        if let data = try? JSONEncoder().encode(persisted) {
            UserDefaults.standard.set(data, forKey: Self.sessionsKey)
        }
        if let data = try? JSONEncoder().encode(groups) {
            UserDefaults.standard.set(data, forKey: Self.groupsKey)
        }
        if let activeId = activeSessionId {
            UserDefaults.standard.set(activeId.uuidString, forKey: Self.activeSessionKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.activeSessionKey)
        }
    }

    func updateWorkingDirectory(_ id: UUID, directory: String) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        guard sessions[index].workingDirectory != directory else { return }
        Log.debug("\(sessions[index].projectName) cwd -> \(directory)", category: "terminal")
        sessions[index].workingDirectory = directory
        persistSessions()
    }

    // MARK: - Claude conversations

    /// Records which Claude Code conversation is open in each running tab, so the tab can
    /// resume it after Notchy or the Mac restarts. Tabs whose terminal hasn't been started
    /// since launch keep what was saved for them.
    /// - Parameter isQuitting: Only pick up changes; a claude that is already gone may have
    ///   been ended by the same shutdown, so its conversation is kept.
    func updateClaudeSessions(isQuitting: Bool = false) {
        var changed = false
        for index in sessions.indices {
            let session = sessions[index]
            let record: ClaudeSessionRecord?
            switch TerminalManager.shared.claudeState(for: session.id, configDir: claudeConfigDir(for: session)) {
            case .running(let found): record = found
            case .notRunning where !isQuitting: record = nil
            case .notRunning, .unknown: continue
            }
            guard session.claudeSession != record else { continue }
            sessions[index].claudeSession = record
            Log.info("\(session.projectName) claude session -> \(record?.sessionId.uuidString.lowercased() ?? "none")", category: "session")
            changed = true
        }
        if changed { persistSessions() }
    }

    // MARK: - Usage tracking

    /// A tab counts as recently used (green in the tab bar) for this long after its last input.
    static let recentUseWindow: TimeInterval = 24 * 60 * 60
    /// Input is recorded at most this often per tab, so typing doesn't rewrite
    /// UserDefaults (and redraw the tab bar) on every keystroke.
    private static let usageRecordInterval: TimeInterval = 10

    /// Called when the user types, pastes or drops something into a tab's terminal.
    func recordUse(of id: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        let now = Date()
        if let last = sessions[index].lastUsedAt, now.timeIntervalSince(last) < Self.usageRecordInterval { return }
        sessions[index].lastUsedAt = now
        persistSessions()
    }

    static func isRecentlyUsed(_ session: TerminalSession, now: Date = Date()) -> Bool {
        guard let last = session.lastUsedAt else { return false }
        return now.timeIntervalSince(last) < recentUseWindow
    }

    /// Sessions ordered by most recent use; never-used ones last, in tab order.
    var sessionsByRecentUse: [TerminalSession] {
        sessions.enumerated().sorted { a, b in
            switch (a.element.lastUsedAt, b.element.lastUsedAt) {
            case let (x?, y?): return x > y
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return a.offset < b.offset
            }
        }.map(\.element)
    }

    /// Start or stop the polling timer based on pinned state
    private func updatePollingTimer() {
        pollingTimer?.invalidate()
        pollingTimer = nil

        if isPinned {
            pollingTimer = Timer.scheduledTimer(withTimeInterval: Self.pollingInterval, repeats: true) { [weak self] _ in
                self?.detectAllXcodeProjectsAsync()
            }
        }
    }

    /// Called when the panel gains focus — trigger a fresh Xcode scan
    func panelDidBecomeKey() {
        detectAllXcodeProjectsAsync()
    }

    /// Scans for all open Xcode projects — adds new ones, updates active set.
    /// Runs AppleScript on a background thread to avoid blocking UI.
    func detectAllXcodeProjectsAsync() {
        guard SettingsManager.shared.xcodeIntegrationEnabled else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let projects = XcodeDetector.shared.detectAllProjects()
            DispatchQueue.main.async {
                self.applyDetectedProjects(projects)
            }
        }
    }

    /// Detect projects + auto-switch to frontmost, all async
    func detectAndSwitchAsync() {
        guard SettingsManager.shared.xcodeIntegrationEnabled else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let allProjects = XcodeDetector.shared.detectAllProjects()
            let frontProject = XcodeDetector.shared.detectFrontmostProject()
            DispatchQueue.main.async {
                self.applyDetectedProjects(allProjects)
                if let project = frontProject {
                    _ = self.autoSwitchToProject(project)
                }
            }
        }
    }

    private func applyDetectedProjects(_ projects: [XcodeProject]) {
        let detectedNames = Set(projects.map(\.name))
        activeXcodeProjects = detectedNames
        hasCompletedInitialDetection = true

        // Two-phase dismiss: mark absent projects, then clear ones that reappeared
        for name in dismissedProjects.keys {
            if !detectedNames.contains(name) {
                dismissedProjects[name] = true  // observed absent
            }
        }
        for name in detectedNames {
            if dismissedProjects[name] == true {
                dismissedProjects.removeValue(forKey: name)  // reappeared after absence → allow recreation
            }
        }


        for project in projects {
            guard !sessions.contains(where: { $0.projectName == project.name }),
                  dismissedProjects[project.name] == nil else { continue }
            let session = TerminalSession(
                projectName: project.name,
                projectPath: project.path,
                workingDirectory: project.directoryPath,
                started: false
            )
            Log.info("Detected Xcode project \(project.name), adding session", category: "session")
            sessions.append(session)
        }
        normalizeSessionOrder()
        persistSessions()
    }

    /// Auto-switch to existing session for a project (left-click behavior).
    /// Only switches if the session hasn't been selected before (new tab).
    func autoSwitchToProject(_ project: XcodeProject) -> Bool {
        guard dismissedProjects[project.name] == nil else { return false }

        if let index = sessions.firstIndex(where: { $0.projectName == project.name }) {
            // Only auto-switch to tabs the user hasn't selected yet
            guard !sessions[index].hasBeenSelected else { return false }
            sessions[index].hasBeenSelected = true
            activeSessionId = sessions[index].id
            startSessionIfNeeded(sessions[index].id)
            return true
        }
        return false
    }

    /// Select a tab — auto-starts the terminal only if the project's Xcode instance is active
    func selectSession(_ id: UUID) {
        activeSessionId = id
        if let index = sessions.firstIndex(where: { $0.id == id }) {
            sessions[index].hasBeenSelected = true
            let session = sessions[index]
            expandGroup(session.groupId)
            // Auto-start if it's a plain terminal (no project) or the project is open in Xcode
            if session.projectPath == nil || activeXcodeProjects.contains(session.projectName) {
                startSessionIfNeeded(id)
            }
            // Expand terminal if collapsed when user taps a tab
            if !isTerminalExpanded {
                isTerminalExpanded = true
                NotificationCenter.default.post(name: .NotchyExpandPanel, object: nil)
            }
        }
        persistSessions()
    }

    /// Mark session as started (terminal will be created when view renders)
    func startSessionIfNeeded(_ id: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        if !sessions[index].hasStarted {
            sessions[index].hasStarted = true
        }
    }

    /// "+" button: creates a plain terminal session with no project association,
    /// in the same group (and so with the same Claude login) as the selected tab.
    func createQuickSession() {
        createQuickSession(inGroup: activeSession?.groupId)
    }

    func createQuickSession(inGroup groupId: UUID?) {
        let session = TerminalSession(
            projectName: "Terminal",
            started: true,
            groupId: groups.contains(where: { $0.id == groupId }) ? groupId : nil
        )
        sessions.append(session)
        normalizeSessionOrder()
        expandGroup(session.groupId)
        activeSessionId = session.id
        Log.info("Created quick terminal session", category: "session")
        persistSessions()
    }

    // MARK: - Tab groups

    func group(withId id: UUID?) -> TabGroup? {
        guard let id else { return nil }
        return groups.first { $0.id == id }
    }

    /// The Claude Code config directory a tab's terminal runs with; nil means the default login.
    func claudeConfigDir(for session: TerminalSession) -> String? {
        group(withId: session.groupId)?.claudeConfigDir
    }

    func sessions(inGroup groupId: UUID?) -> [TerminalSession] {
        sessions.filter { $0.groupId == groupId }
    }

    /// Keeps every group's tabs next to each other: ungrouped tabs first, then one
    /// run per group in group order. Order within a run is left alone.
    private func normalizeSessionOrder() {
        var rank: [UUID: Int] = [:]
        for (index, group) in groups.enumerated() { rank[group.id] = index }
        // A tab whose group no longer exists goes back to being ungrouped.
        for index in sessions.indices {
            if let groupId = sessions[index].groupId, rank[groupId] == nil {
                sessions[index].groupId = nil
            }
        }
        let sorted = sessions.enumerated().sorted { a, b in
            let rankA = a.element.groupId.flatMap { rank[$0] } ?? -1
            let rankB = b.element.groupId.flatMap { rank[$0] } ?? -1
            return rankA != rankB ? rankA < rankB : a.offset < b.offset
        }.map(\.element)
        if sorted.map(\.id) != sessions.map(\.id) {
            sessions = sorted
        }
    }

    /// Restarts the tab's shell if one is running, so it starts again with its
    /// group's current environment. Tabs that haven't been opened yet need nothing.
    private func restartIfRunning(_ id: UUID) {
        guard TerminalManager.shared.hasTerminal(for: id) else { return }
        restartSession(id)
    }

    /// How many running terminals would be restarted (ending whatever runs in
    /// them) by moving this tab to `groupId`. The UI confirms first when it's not zero.
    func restartsNeeded(movingSession id: UUID, toGroup groupId: UUID?) -> Int {
        guard let session = sessions.first(where: { $0.id == id }),
              TerminalManager.shared.hasTerminal(for: id) else { return 0 }
        return claudeConfigDir(for: session) != group(withId: groupId)?.claudeConfigDir ? 1 : 0
    }

    /// Running terminals in a group. Changing the group's login, or removing a
    /// group that has its own login, restarts these.
    func runningTerminalCount(inGroup groupId: UUID) -> Int {
        sessions.filter { $0.groupId == groupId && TerminalManager.shared.hasTerminal(for: $0.id) }.count
    }

    @discardableResult
    func createGroup(name: String, separateLogin: Bool, adding sessionId: UUID? = nil) -> UUID {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? "Group \(groups.count + 1)" : trimmed
        let usedColors = Set(groups.map(\.color))
        let color = TabGroupColor.allCases.first { !usedColors.contains($0) }
            ?? TabGroupColor.allCases[groups.count % TabGroupColor.allCases.count]
        let group = TabGroup(
            id: UUID(),
            name: finalName,
            color: color,
            usesSeparateLogin: separateLogin,
            profileDirectory: separateLogin ? ClaudeProfiles.createDirectory(named: finalName) : nil
        )
        groups.append(group)
        Log.info("Created tab group \(finalName) (claude config: \(group.claudeConfigDir ?? "default"))", category: "session")
        if let sessionId {
            moveSession(sessionId, toGroup: group.id)
        } else {
            persistSessions()
        }
        return group.id
    }

    /// Puts a tab into a group (nil takes it out of its group). If that changes the
    /// Claude login the tab runs with, its terminal is restarted.
    func moveSession(_ id: UUID, toGroup groupId: UUID?) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        let target = group(withId: groupId)
        guard sessions[index].groupId != target?.id else { return }
        let needsRestart = claudeConfigDir(for: sessions[index]) != target?.claudeConfigDir
        sessions[index].groupId = target?.id
        // Join at the end of the new group rather than wherever the tab happened to be.
        let session = sessions.remove(at: index)
        sessions.append(session)
        normalizeSessionOrder()
        if needsRestart { restartIfRunning(id) }
        persistSessions()
    }

    func renameGroup(_ id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = groups.firstIndex(where: { $0.id == id }) else { return }
        // The profile directory keeps its original name; moving it would sign the group out.
        groups[index].name = trimmed
        persistSessions()
    }

    func setGroupColor(_ id: UUID, to color: TabGroupColor) {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[index].color = color
        persistSessions()
    }

    func toggleGroupCollapsed(_ id: UUID) {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[index].isCollapsed.toggle()
        persistSessions()
    }

    /// Shows a tab the user just picked or created, if its group is collapsed.
    private func expandGroup(_ id: UUID?) {
        guard let index = groups.firstIndex(where: { $0.id == id }), groups[index].isCollapsed else { return }
        groups[index].isCollapsed = false
    }

    /// Switches a group between its own Claude login and the default one, restarting
    /// its running terminals so they pick up the change.
    func setGroupUsesSeparateLogin(_ id: UUID, _ separate: Bool) {
        guard let index = groups.firstIndex(where: { $0.id == id }),
              groups[index].usesSeparateLogin != separate else { return }
        if separate && groups[index].profileDirectory == nil {
            groups[index].profileDirectory = ClaudeProfiles.createDirectory(named: groups[index].name)
        }
        groups[index].usesSeparateLogin = separate
        Log.info("Tab group \(groups[index].name) now uses claude config: \(groups[index].claudeConfigDir ?? "default")", category: "session")
        for session in sessions(inGroup: id) {
            restartIfRunning(session.id)
        }
        persistSessions()
    }

    /// Removes a group and leaves its tabs ungrouped (on the default login). Its
    /// profile directory, if any, stays on disk so the login isn't lost by accident.
    func removeGroup(_ id: UUID) {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        let group = groups.remove(at: index)
        Log.info("Removed tab group \(group.name)", category: "session")
        let members = sessions.filter { $0.groupId == id }.map(\.id)
        normalizeSessionOrder() // clears the dangling group ids
        if group.claudeConfigDir != nil {
            members.forEach(restartIfRunning)
        }
        persistSessions()
    }

    /// Moves a session to `index` in the tab order (index counted after removal).
    func moveSession(_ id: UUID, to index: Int, persist: Bool = true) {
        guard let from = sessions.firstIndex(where: { $0.id == id }) else { return }
        let session = sessions.remove(at: from)
        sessions.insert(session, at: max(0, min(index, sessions.count)))
        if persist { persistSessions() }
    }

    func persistSessionOrder() {
        persistSessions()
    }

    func renameSession(_ id: UUID, to newName: String) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[index].projectName = newName
        persistSessions()
    }

    func updateTerminalStatus(_ id: UUID, status: TerminalStatus) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        if sessions[index].terminalStatus != status {
            let previous = sessions[index].terminalStatus
            Log.debug("\(sessions[index].projectName): \(previous) -> \(status)", category: "status")
            sessions[index].terminalStatus = status
            updateSleepPrevention()

            if status == .working && previous != .working {
                sessions[index].workingStartedAt = Date()
            }
            // Claude stopped in a tab the user isn't looking at: flag it until they open it.
            if previous == .working && status != .working && id != activeSessionId {
                sessions[index].hasUnseenUpdate = true
            }
            if status == .waitingForInput && previous != .waitingForInput {
                playSound(named: "waitingForInput")
                if isPinned && !isTerminalExpanded && id == activeSessionId {
                    isTerminalExpanded = true
                    NotificationCenter.default.post(name: .NotchyExpandPanel, object: nil)
                }
            }
            else if status == .taskCompleted && previous != .taskCompleted {
                playSound(named: "taskCompleted")
            }
            else if status == .idle && previous == .working {
                // Delay 3s before treating as "task completed" — Claude sometimes
                // goes working → idle → working again briefly.
                let workingStartedAt = sessions[index].workingStartedAt
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(3))
                    guard let idx = self.sessions.firstIndex(where: { $0.id == id }),
                          self.sessions[idx].terminalStatus == .idle else { return }
                    // Only trigger taskCompleted for tasks that ran >10s
                    if let started = workingStartedAt, Date().timeIntervalSince(started) < 10 {
                        return
                    }
                    SessionStore.shared.updateTerminalStatus(id, status: .taskCompleted)
                    // Auto-clear taskCompleted after 3 seconds
                    try? await Task.sleep(for: .seconds(3))
                    guard let idx2 = self.sessions.firstIndex(where: { $0.id == id }),
                          self.sessions[idx2].terminalStatus == .taskCompleted else { return }
                    self.sessions[idx2].terminalStatus = .idle
                    NotificationCenter.default.post(name: .NotchyNotchStatusChanged, object: nil)
                }
            }
        }
    }

    private func playSound(named name: String) {
        guard SettingsManager.shared.soundsEnabled else { return }
        let now = Date()
        guard now.timeIntervalSince(lastSoundPlayedAt) >= 1.0 else { return }
        guard let url = Bundle.main.url(forResource: name, withExtension: "mp3") else { return }
        do {
            audioPlayer = try AVAudioPlayer(contentsOf: url)
            audioPlayer?.play()
            lastSoundPlayedAt = now
        } catch {}
    }

    private func updateSleepPrevention() {
        let anyWorking = sessions.contains { $0.terminalStatus == .working }
        if anyWorking && sleepActivity == nil {
            sleepActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .suddenTerminationDisabled],
                reason: "Claude is working"
            )
        } else if !anyWorking, let activity = sleepActivity {
            ProcessInfo.processInfo.endActivity(activity)
            sleepActivity = nil
        }
    }

    /// Close tab: removes the session entirely and dismisses the project from auto-detection
    /// Refresh the lastCheckpoint for the active session
    func refreshLastCheckpoint() {
        guard let session = activeSession,
              let dir = session.projectPath else {
            lastCheckpoint = nil
            lastCheckpointProjectName = nil
            lastCheckpointProjectDir = nil
            return
        }
        let projectDir = (dir as NSString).deletingLastPathComponent
        let sessionId = session.id
        CheckpointManager.shared.checkpoints(for: session.projectName, in: projectDir) { [weak self] checkpoints in
            guard let self, self.activeSessionId == sessionId else { return } // user switched tabs meanwhile
            self.lastCheckpoint = checkpoints.first
            self.lastCheckpointProjectName = session.projectName
            self.lastCheckpointProjectDir = projectDir
        }
    }

    /// Restore the most recent checkpoint for the active session
    func restoreLastCheckpoint() {
        guard let checkpoint = lastCheckpoint,
              let projectDir = lastCheckpointProjectDir else { return }
        checkpointStatus = "Restoring checkpoint…"
        DispatchQueue.global(qos: .userInitiated).async {
            try? CheckpointManager.shared.restoreCheckpoint(checkpoint, to: projectDir)
            DispatchQueue.main.async {
                self.checkpointStatus = nil
                self.lastCheckpoint = nil
            }
        }
    }

    /// Create a checkpoint with progress status
    func createCheckpointForActiveSession() {
        guard let session = activeSession,
              let dir = session.projectPath else { return }
        let projectDir = (dir as NSString).deletingLastPathComponent
        let projectName = session.projectName
        checkpointStatus = "Saving checkpoint…"
        DispatchQueue.global(qos: .userInitiated).async {
            try? CheckpointManager.shared.createCheckpoint(projectName: projectName, projectDirectory: projectDir)
            DispatchQueue.main.async {
                self.refreshLastCheckpoint()
                self.checkpointStatus = nil
            }
        }
    }

    /// Create a checkpoint for a specific session by ID
    func createCheckpoint(for sessionId: UUID) {
        guard let session = sessions.first(where: { $0.id == sessionId }),
              let dir = session.projectPath else { return }
        let projectDir = (dir as NSString).deletingLastPathComponent
        let projectName = session.projectName
        checkpointStatus = "Saving checkpoint…"
        DispatchQueue.global(qos: .userInitiated).async {
            try? CheckpointManager.shared.createCheckpoint(projectName: projectName, projectDirectory: projectDir)
            DispatchQueue.main.async {
                self.refreshLastCheckpoint()
                self.checkpointStatus = nil
            }
        }
    }

    /// Sessions that have a project path (eligible for checkpoints)
    var checkpointEligibleSessions: [TerminalSession] {
        sessions.filter { $0.projectPath != nil }
    }

    /// Restore a specific checkpoint for a session
    func restoreCheckpoint(_ checkpoint: Checkpoint, for sessionId: UUID) {
        guard let session = sessions.first(where: { $0.id == sessionId }),
              let dir = session.projectPath else { return }
        let projectDir = (dir as NSString).deletingLastPathComponent
        checkpointStatus = "Restoring checkpoint…"
        DispatchQueue.global(qos: .userInitiated).async {
            try? CheckpointManager.shared.restoreCheckpoint(checkpoint, to: projectDir)
            DispatchQueue.main.async {
                self.checkpointStatus = nil
                self.refreshLastCheckpoint()
            }
        }
    }

    func restartSession(_ id: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        Log.info("Restarting session \(sessions[index].projectName)", category: "session")
        TerminalManager.shared.destroyTerminal(for: id)
        sessions[index].terminalStatus = .idle
        sessions[index].hasUnseenUpdate = false
        sessions[index].generation += 1
    }

    func closeSession(_ id: UUID) {
        if let session = sessions.first(where: { $0.id == id }) {
            Log.info("Closing session \(session.projectName)", category: "session")
            dismissedProjects[session.projectName] = false
        }
        TerminalManager.shared.destroyTerminal(for: id)
        sessions.removeAll { $0.id == id }
        if activeSessionId == id {
            activeSessionId = sessions.first?.id
        }
        persistSessions()
    }
}
