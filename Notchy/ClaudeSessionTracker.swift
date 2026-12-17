import Darwin
import Foundation

/// The Claude Code conversation that was open in a tab, kept with the tab so it can
/// be resumed when the tab's terminal starts again.
struct ClaudeSessionRecord: Codable, Equatable {
    let sessionId: UUID
    /// Where claude was running. The tab's own `workingDirectory` can lag behind it: the
    /// shell only reports its directory at a prompt, so a one-liner like
    /// `cd project && claude` isn't seen until claude exits.
    let directory: String
    /// Whether claude was started with `--dangerously-skip-permissions`.
    let skipsPermissions: Bool
}

/// Finds out which Claude Code conversation is open in a terminal.
///
/// Every running claude keeps `<config dir>/sessions/<pid>.json` up to date with its
/// session id, also when `/clear` or `/resume` switches to another conversation. The pid
/// comes from the terminal's foreground process group, so this works however claude was
/// started (typed, through a shell function, or by Notchy) and needs no hooks in the
/// user's Claude settings.
enum ClaudeSessionTracker {
    private static let skipPermissionsFlag = "--dangerously-skip-permissions"

    private struct SessionFile: Decodable {
        let sessionId: UUID
        let cwd: String
        /// Milliseconds since 1970.
        let startedAt: Double
    }

    /// The conversation open in the terminal behind `ptyDescriptor`, or nil when claude
    /// isn't its foreground program.
    static func current(ptyDescriptor: Int32, configDir: String?) -> ClaudeSessionRecord? {
        let group = tcgetpgrp(ptyDescriptor)
        guard group > 0 else { return nil }
        let directory = ((configDir ?? ClaudeProfiles.defaultConfigDir) as NSString).appendingPathComponent("sessions")
        // Usually claude leads the group; started by a wrapper script, it is another member.
        for pid in processes(inGroup: group) {
            let path = (directory as NSString).appendingPathComponent("\(pid).json")
            guard let data = FileManager.default.contents(atPath: path),
                  let file = try? JSONDecoder().decode(SessionFile.self, from: data),
                  // A file left by a crashed claude can carry a pid that is in use again.
                  let processStart = startTime(of: pid), file.startedAt / 1000 >= processStart - 1
            else { continue }
            return ClaudeSessionRecord(
                sessionId: file.sessionId,
                directory: file.cwd,
                skipsPermissions: arguments(of: pid).contains(skipPermissionsFlag)
            )
        }
        return nil
    }

    /// The command that brings a conversation back. One that has no transcript (nothing was
    /// said yet, or Claude Code cleaned it up) can't be resumed, so claude starts fresh.
    static func launchCommand(for record: ClaudeSessionRecord, configDir: String?) -> String {
        var command = "claude"
        if hasTranscript(record.sessionId, configDir: configDir) {
            command += " --resume \(record.sessionId.uuidString.lowercased())"
        }
        if record.skipsPermissions {
            command += " \(skipPermissionsFlag)"
        }
        return command
    }

    /// Transcripts are `<config dir>/projects/<folder>/<session id>.jsonl`.
    private static func hasTranscript(_ sessionId: UUID, configDir: String?) -> Bool {
        let projects = ((configDir ?? ClaudeProfiles.defaultConfigDir) as NSString).appendingPathComponent("projects")
        // In a profile `projects` is a symlink, which contentsOfDirectory follows.
        let folders = (try? FileManager.default.contentsOfDirectory(atPath: projects)) ?? []
        let name = "\(sessionId.uuidString.lowercased()).jsonl"
        return folders.contains {
            FileManager.default.fileExists(atPath: "\(projects)/\($0)/\(name)")
        }
    }

    // MARK: - Process info

    private static func processes(inGroup group: pid_t) -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: 64)
        let bytes = proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(group), &pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        guard bytes > 0 else { return [] }
        let found = pids.prefix(Int(bytes) / MemoryLayout<pid_t>.stride).filter { $0 > 0 }
        // The leader first: it is claude itself in all but the wrapper case.
        return found.filter { $0 == group } + found.filter { $0 != group }
    }

    /// Seconds since 1970.
    private static func startTime(of pid: pid_t) -> Double? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Double(info.pbi_start_tvsec)
    }

    private static func arguments(of pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0 else { return [] }
        // Layout: argc, executable path, NUL padding, then argc NUL-terminated arguments
        // (and after those the environment, which must not be searched).
        let header = MemoryLayout<Int32>.size
        guard size > header else { return [] }
        let count = buffer.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        var rest = buffer[header..<size]
        rest = rest.drop { $0 != 0 }.drop { $0 == 0 }
        return rest.split(separator: 0, maxSplits: max(count, 0), omittingEmptySubsequences: false)
            .prefix(count)
            .map { String(decoding: $0, as: UTF8.self) }
    }
}
