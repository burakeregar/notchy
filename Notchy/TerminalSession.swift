import Foundation

enum TerminalStatus: Equatable {
    /// Default — no special activity detected
    case idle
    /// Claude is working (status line matches token counter pattern)
    case working
    /// Claude is waiting for user input ("Esc to cancel")
    case waitingForInput
    /// Claude was interrupted by the user (Esc pressed)
    case interrupted
    /// Claude finished a task (confirmed via idle timer line after working)
    case taskCompleted
}

struct TerminalSession: Identifiable {
    let id: UUID
    var projectName: String
    var projectPath: String?
    var workingDirectory: String
    var hasStarted: Bool
    var terminalStatus: TerminalStatus
    var generation: Int
    /// Whether the user has ever manually selected this tab
    var hasBeenSelected: Bool
    let createdAt: Date
    /// When the session most recently entered the .working state
    var workingStartedAt: Date?
    /// When the user last typed, pasted or dropped something into this tab.
    /// Claude's own activity (e.g. auto-compact) doesn't count.
    var lastUsedAt: Date?
    /// Claude stopped working while another tab was selected, and the user hasn't
    /// opened this tab since. Drawn as a blue dot in the tab bar.
    var hasUnseenUpdate = false
    /// The tab group this tab belongs to, or nil when it isn't in one.
    var groupId: UUID?
    /// The Claude Code conversation open in this tab, resumed when its terminal next
    /// starts. Nil when claude isn't running in it.
    var claudeSession: ClaudeSessionRecord?

    init(projectName: String, projectPath: String? = nil, workingDirectory: String? = nil, started: Bool = false, groupId: UUID? = nil) {
        self.id = UUID()
        self.projectName = projectName
        self.projectPath = projectPath
        self.workingDirectory = workingDirectory ?? projectPath ?? NSHomeDirectory()
        self.hasStarted = started
        self.terminalStatus = .idle
        self.generation = 0
        self.hasBeenSelected = started // if started immediately (e.g. "+" button), mark as selected
        self.createdAt = Date()
        self.groupId = groupId
    }

    /// Restore a session from persisted data
    init(persisted: PersistedSession) {
        self.id = persisted.id
        self.projectName = persisted.projectName
        self.projectPath = persisted.projectPath
        self.workingDirectory = persisted.workingDirectory.isEmpty ? NSHomeDirectory() : persisted.workingDirectory
        self.hasStarted = false
        self.terminalStatus = .idle
        self.generation = 0
        self.hasBeenSelected = false
        self.createdAt = Date()
        self.lastUsedAt = persisted.lastUsedAt
        self.groupId = persisted.groupId
        self.claudeSession = persisted.claudeSession
    }
}

/// Lightweight Codable representation for UserDefaults persistence
struct PersistedSession: Codable {
    let id: UUID
    let projectName: String
    let projectPath: String?
    let workingDirectory: String
    /// Optional so sessions saved before this field existed still decode.
    let lastUsedAt: Date?
    /// Optional so sessions saved before tab groups existed still decode.
    var groupId: UUID? = nil
    /// Optional so sessions saved before conversations were remembered still decode.
    var claudeSession: ClaudeSessionRecord? = nil
}

/// A named, colored run of tabs in the tab bar, like a browser tab group.
/// A group can also give its tabs their own Claude Code login (see `ClaudeProfiles`).
struct TabGroup: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
    var color: TabGroupColor
    /// When true, tabs in this group run with `CLAUDE_CONFIG_DIR` pointing at `profileDirectory`.
    var usesSeparateLogin: Bool
    /// Created the first time a separate login is turned on, and kept afterwards so
    /// turning it off and on again returns to the same account.
    var profileDirectory: String?
    /// Collapsed groups show only their chip (plus the selected tab, if it is one of theirs).
    var isCollapsed = false

    /// The Claude Code config directory for this group's tabs; nil means the default one.
    var claudeConfigDir: String? {
        usesSeparateLogin ? profileDirectory : nil
    }
}

enum TabGroupColor: String, Codable, CaseIterable, Identifiable {
    case blue, purple, pink, red, orange, yellow, cyan

    var id: String { rawValue }
    var displayName: String { rawValue.capitalized }
}
