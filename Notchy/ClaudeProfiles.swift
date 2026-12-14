import Foundation

/// Separate Claude Code logins for tab groups.
///
/// Claude Code keeps its login, settings and history in one config directory
/// (`~/.claude` by default) and uses a different one when `CLAUDE_CONFIG_DIR` is
/// set. A directory of its own is therefore a login of its own: tabs started with
/// it sign in independently of the default account.
///
/// Only the account should differ, so everything in `sharedItems` is symlinked
/// back to `~/.claude`.
///
/// `.claude.json` can't be linked the same way: next to the user's MCP servers,
/// trusted folders and onboarding state it records which account is signed in.
/// `syncGlobalConfig` copies just those shareable parts from the main file into the
/// profile's own one instead. It's one-way (main to profile) so Notchy never writes
/// to the main account's file.
///
/// What stays per profile: the account and its credentials (including MCP servers'
/// own OAuth sign-ins), prompt history and caches.
enum ClaudeProfiles {
    static var defaultConfigDir: String {
        (NSHomeDirectory() as NSString).appendingPathComponent(".claude")
    }

    /// Parent of all profile directories. In the home folder and free of spaces so a
    /// profile is easy to use outside Notchy too: `CLAUDE_CONFIG_DIR=~/.claude-notchy/work claude`.
    static var root: String {
        (NSHomeDirectory() as NSString).appendingPathComponent(".claude-notchy")
    }

    /// Claude Code's global config for the default login. With `CLAUDE_CONFIG_DIR`
    /// set, the same file lives inside that directory instead.
    static var defaultGlobalConfigPath: String {
        (NSHomeDirectory() as NSString).appendingPathComponent(".claude.json")
    }

    private static let globalConfigName = ".claude.json"
    /// Remembers which MCP servers a sync copied in, so one removed from the main
    /// config is removed here too while servers added inside the profile are kept.
    private static let syncStateName = ".notchy-sync.json"

    /// Top-level settings copied once, when the profile doesn't have them yet, so a
    /// new profile skips the first-run screens and goes straight to signing in.
    private static let copiedOnceKeys = [
        "hasCompletedOnboarding",
        "lastOnboardingVersion",
        "lastReleaseNotesSeen",
        "theme",
        "editorMode",
    ]
    /// Per-folder approvals; once given in the main config they hold in the profile too.
    private static let projectApprovalFlags = [
        "hasTrustDialogAccepted",
        "hasClaudeMdExternalIncludesApproved",
        "hasClaudeMdExternalIncludesWarningShown",
        "hasCompletedProjectOnboarding",
    ]
    /// Per-folder lists whose main-config entries are added to the profile's.
    private static let projectMergedLists = [
        "allowedTools",
        "enabledMcpjsonServers",
    ]

    /// Entries of `~/.claude` that every profile shares: configuration, plus
    /// `projects` (transcripts and per-project memory) so a conversation started
    /// under one account can be resumed under the other.
    static let sharedItems = [
        "settings.json",
        "CLAUDE.md",
        "keybindings.json",
        "commands",
        "agents",
        "skills",
        "plugins",
        "output-styles",
        "projects",
    ]

    /// Creates a new, uniquely named profile directory for a group and returns its path.
    static func createDirectory(named name: String) -> String {
        let fm = FileManager.default
        let base = slug(for: name)
        var candidate = (root as NSString).appendingPathComponent(base)
        var suffix = 2
        while fm.fileExists(atPath: candidate) {
            candidate = (root as NSString).appendingPathComponent("\(base)-\(suffix)")
            suffix += 1
        }
        prepare(candidate)
        Log.info("Created Claude profile directory \(candidate)", category: "profiles")
        return candidate
    }

    /// Makes sure the directory exists and links any shared item it doesn't have yet.
    /// Called before every terminal start, so items added to `~/.claude` later (a
    /// first CLAUDE.md, say) are picked up too. Never replaces an existing entry.
    static func prepare(_ directory: String) {
        let fm = FileManager.default
        do {
            try fm.createDirectory(atPath: directory, withIntermediateDirectories: true)
        } catch {
            Log.error("Could not create Claude profile directory \(directory): \(error.localizedDescription)", category: "profiles")
            return
        }
        for item in sharedItems {
            let source = (defaultConfigDir as NSString).appendingPathComponent(item)
            let link = (directory as NSString).appendingPathComponent(item)
            // Skip what isn't there to share: a dangling link would make Claude Code's
            // own "create if missing" fail for directories.
            guard fm.fileExists(atPath: source) else { continue }
            // attributesOfItem doesn't follow links, so this also sees a broken link.
            guard (try? fm.attributesOfItem(atPath: link)) == nil else { continue }
            do {
                try fm.createSymbolicLink(atPath: link, withDestinationPath: source)
            } catch {
                Log.warning("Could not link \(item) into \(directory): \(error.localizedDescription)", category: "profiles")
            }
        }
        syncGlobalConfig(from: defaultGlobalConfigPath, toProfile: directory)
    }

    // MARK: - Global config (.claude.json)

    /// Brings the profile's `.claude.json` up to date with the shareable parts of the
    /// main one: user-scoped MCP servers, per-folder trust, approvals and MCP servers,
    /// and the onboarding state. Everything else in the profile's file is left as is.
    static func syncGlobalConfig(from sourcePath: String, toProfile directory: String) {
        guard let source = readJSONObject(atPath: sourcePath) else { return }
        let configPath = (directory as NSString).appendingPathComponent(globalConfigName)
        let statePath = (directory as NSString).appendingPathComponent(syncStateName)
        let fm = FileManager.default

        // A claude running in this profile rewrites the file now and then. If it does
        // so between our read and write, start over rather than undo its change.
        for _ in 0..<3 {
            let stamp = modificationDate(atPath: configPath)
            let existing: [String: Any]
            if fm.fileExists(atPath: configPath) {
                // Unreadable or not JSON: leave it to Claude Code.
                guard let parsed = readJSONObject(atPath: configPath) else { return }
                existing = parsed
            } else {
                existing = [:]
            }
            let state = readJSONObject(atPath: statePath) ?? [:]

            var config = existing
            var newState: [String: Any] = [:]

            for key in copiedOnceKeys where config[key] == nil {
                if let value = source[key] { config[key] = value }
            }
            // Done once in the main config is done: also covers a profile that was
            // opened, and left mid-onboarding, before this sync existed.
            if source["hasCompletedOnboarding"] as? Bool == true, config["hasCompletedOnboarding"] as? Bool != true {
                config["hasCompletedOnboarding"] = true
            }

            var servers = config["mcpServers"] as? [String: Any] ?? [:]
            newState["mcpServers"] = mirror(
                source["mcpServers"] as? [String: Any] ?? [:],
                into: &servers,
                previouslySynced: state["mcpServers"] as? [String] ?? []
            )
            if !servers.isEmpty || config["mcpServers"] != nil { config["mcpServers"] = servers }

            let sourceProjects = source["projects"] as? [String: Any] ?? [:]
            let syncedProjectServers = state["projectMcpServers"] as? [String: [String]] ?? [:]
            var projects = config["projects"] as? [String: Any] ?? [:]
            var newProjectServers: [String: [String]] = [:]
            // Also visit folders that only remain in the sync state, to drop their servers.
            for path in Set(sourceProjects.keys).union(syncedProjectServers.keys) {
                let sourceEntry = sourceProjects[path] as? [String: Any] ?? [:]
                var entry = projects[path] as? [String: Any] ?? [:]

                for flag in projectApprovalFlags where sourceEntry[flag] as? Bool == true {
                    entry[flag] = true
                }
                for key in projectMergedLists {
                    let wanted = sourceEntry[key] as? [String] ?? []
                    var current = entry[key] as? [String] ?? []
                    let missing = wanted.filter { !current.contains($0) }
                    guard !missing.isEmpty else { continue }
                    current.append(contentsOf: missing)
                    entry[key] = current
                }
                if entry["disabledMcpjsonServers"] == nil, let disabled = sourceEntry["disabledMcpjsonServers"] {
                    entry["disabledMcpjsonServers"] = disabled
                }

                var projectServers = entry["mcpServers"] as? [String: Any] ?? [:]
                let synced = mirror(
                    sourceEntry["mcpServers"] as? [String: Any] ?? [:],
                    into: &projectServers,
                    previouslySynced: syncedProjectServers[path] ?? []
                )
                if !synced.isEmpty { newProjectServers[path] = synced }
                if !projectServers.isEmpty || entry["mcpServers"] != nil { entry["mcpServers"] = projectServers }

                if !entry.isEmpty { projects[path] = entry }
            }
            if !projects.isEmpty { config["projects"] = projects }
            newState["projectMcpServers"] = newProjectServers

            if !NSDictionary(dictionary: config).isEqual(to: existing) {
                guard modificationDate(atPath: configPath) == stamp else { continue }
                // The file can hold MCP server tokens: owner-only, like Claude Code's own.
                guard writeJSONObject(config, toPath: configPath, permissions: 0o600) else { return }
                Log.info("Synced MCP servers, folder trust and onboarding into \(configPath)", category: "profiles")
            }
            if !NSDictionary(dictionary: newState).isEqual(to: state) {
                _ = writeJSONObject(newState, toPath: statePath, permissions: 0o600)
            }
            return
        }
        Log.warning("Gave up syncing \(configPath): it kept changing", category: "profiles")
    }

    /// Makes `target` carry every server in `source` (replacing same-named ones, so
    /// edits carry over) and drops servers an earlier sync copied that `source` no
    /// longer has. Returns the names now owed to the sync.
    private static func mirror(_ source: [String: Any], into target: inout [String: Any], previouslySynced: [String]) -> [String] {
        for name in previouslySynced where source[name] == nil {
            target.removeValue(forKey: name)
        }
        for (name, server) in source {
            target[name] = server
        }
        return source.keys.sorted()
    }

    private static func readJSONObject(atPath path: String) -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func modificationDate(atPath path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    /// Writes to a temporary file in the same folder and renames it into place, so a
    /// reader never sees a half-written file.
    private static func writeJSONObject(_ object: [String: Any], toPath path: String, permissions: Int) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .withoutEscapingSlashes]) else {
            return false
        }
        let temporary = path + ".notchy-\(ProcessInfo.processInfo.processIdentifier).tmp"
        let fm = FileManager.default
        guard fm.createFile(atPath: temporary, contents: data, attributes: [.posixPermissions: permissions]) else {
            Log.warning("Could not write \(temporary)", category: "profiles")
            return false
        }
        guard rename(temporary, path) == 0 else {
            Log.warning("Could not replace \(path): \(String(cString: strerror(errno)))", category: "profiles")
            try? fm.removeItem(atPath: temporary)
            return false
        }
        return true
    }

    /// "Work (client A)" -> "work-client-a"
    private static func slug(for name: String) -> String {
        let folded = name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789")
        let parts = folded.split(whereSeparator: { !allowed.contains($0) })
        let slug = parts.joined(separator: "-")
        return slug.isEmpty ? "profile" : String(slug.prefix(40))
    }
}
