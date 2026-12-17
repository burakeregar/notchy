import Foundation

/// Keeps the Mac and its display awake by running `caffeinate -di` in the
/// background, until stopped or for a fixed time. No terminal tab is involved.
///
/// This is separate from the automatic sleep prevention in `SessionStore`, which
/// only holds while Claude is working and lets the display sleep.
@Observable
final class KeepAwake {
    static let shared = KeepAwake()

    enum Duration: Equatable {
        case untilStopped
        case hours(Int)

        var seconds: Int? {
            switch self {
            case .untilStopped: return nil
            case .hours(let hours): return hours * 3600
            }
        }
    }

    /// What is running now, or nil when the Mac is free to sleep.
    private(set) var duration: Duration?
    /// When a timed run ends; nil for `untilStopped` and when nothing is running.
    private(set) var endsAt: Date?

    @ObservationIgnored private var process: Process?

    var isActive: Bool { duration != nil }

    /// "until stopped" or "until 3:42 PM", for menus and tooltips.
    var statusDescription: String? {
        guard duration != nil else { return nil }
        guard let endsAt else { return "until stopped" }
        return "until " + endsAt.formatted(date: .omitted, time: .shortened)
    }

    /// Time left on a timed run, as "2h 14m", "14m" or "<1m"; nil when there is no end time.
    func remainingDescription(now: Date = Date()) -> String? {
        guard let endsAt else { return nil }
        let seconds = endsAt.timeIntervalSince(now)
        guard seconds >= 60 else { return "<1m" }
        // Round up, so a fresh 1-hour run reads "1h 0m" rather than "59m".
        let minutes = Int((seconds / 60).rounded(.up))
        return minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
    }

    /// Starts keeping the Mac awake, replacing whatever was running.
    func start(_ duration: Duration) {
        stop()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        // -d: keep the display on, -i: no idle sleep. -w ties it to Notchy, so it
        // can't outlive the app (a crash included) and keep the Mac awake unseen.
        var arguments = ["-di", "-w", String(ProcessInfo.processInfo.processIdentifier)]
        if let seconds = duration.seconds {
            arguments += ["-t", String(seconds)]
        }
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] finished in
            DispatchQueue.main.async {
                // Ignore a run that was already replaced or stopped.
                guard let self, self.process === finished else { return }
                Log.info("caffeinate ended (status \(finished.terminationStatus))", category: "keepawake")
                self.clear()
            }
        }

        do {
            try process.run()
        } catch {
            Log.error("Could not start caffeinate: \(error.localizedDescription)", category: "keepawake")
            return
        }
        self.process = process
        self.duration = duration
        self.endsAt = duration.seconds.map { Date().addingTimeInterval(TimeInterval($0)) }
        Log.info("Keeping the Mac awake \(statusDescription ?? "") (caffeinate \(arguments.joined(separator: " ")), pid \(process.processIdentifier))", category: "keepawake")
    }

    func stop() {
        guard let process else { return }
        clear()
        if process.isRunning {
            process.terminate()
            Log.info("Stopped keeping the Mac awake", category: "keepawake")
        }
    }

    private func clear() {
        process = nil
        duration = nil
        endsAt = nil
    }
}
