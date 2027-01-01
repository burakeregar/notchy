import Foundation
import IOKit
import IOKit.ps

/// Keeps the Mac reachable while you're away:
/// - on the charger: no system sleep (`caffeinate -is`); the display may sleep;
/// - lid closed on the charger: `pmset -a disablesleep 1`, through a sudoers rule
///   that allows only that command (installed once with an admin prompt);
/// - on battery: no idle sleep until 20 %, never the lid-closed mode;
/// - serious or critical thermal state: lid-closed mode off.
/// Its on/off state survives restarts, so a crash or update while away keeps it on.
@Observable
final class RemoteReady {
    static let shared = RemoteReady()

    private(set) var isOn: Bool
    /// True while this class has `disablesleep` set.
    private(set) var lidClosedModeActive = false
    private(set) var helperInstalled = false
    private(set) var power = PowerInfo()
    private(set) var lastMessage: String?

    struct PowerInfo: Equatable {
        var onAC: Bool?
        var batteryPercent: Int?
        var charging: Bool?
        var lidClosed: Bool?
    }

    @ObservationIgnored private var caffeinate: Process?
    @ObservationIgnored private var caffeinateArguments: [String] = []
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var powerSource: CFRunLoopSource?
    @ObservationIgnored private var disableSleepInFlight = false

    static let minimumBatteryPercent = 20
    private static let onKey = "remoteReadyOn"
    /// Set while Notchy has `disablesleep` on, so a crash can be cleaned up at next launch.
    private static let disableSleepMarkerKey = "remoteReadyDisableSleepSet"
    static let sudoersPath = "/etc/sudoers.d/notchy-pmset"

    private init() {
        isOn = UserDefaults.standard.bool(forKey: Self.onKey)
    }

    func start() {
        refreshPower()
        Task { await refreshHelperInstalled(); evaluate() }
        if UserDefaults.standard.bool(forKey: Self.disableSleepMarkerKey), !isOn {
            // Left over from a crash while Remote Ready was on, then turned off.
            Task { await setDisableSleep(false) }
        }
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshPower()
                self?.evaluate()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        let context = Unmanaged.passUnretained(self).toOpaque()
        if let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let me = Unmanaged<RemoteReady>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated {
                me.refreshPower()
                me.evaluate()
            }
        }, context)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
            powerSource = source
        }
        NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.evaluate() }
        }
    }

    /// Called at quit: nothing may keep the Mac from sleeping once Notchy is gone.
    func shutdown() {
        stopCaffeinate()
        if lidClosedModeActive || UserDefaults.standard.bool(forKey: Self.disableSleepMarkerKey) {
            Self.runPmsetSync(disable: false)
            UserDefaults.standard.set(false, forKey: Self.disableSleepMarkerKey)
            lidClosedModeActive = false
        }
    }

    func setOn(_ on: Bool) {
        isOn = on
        UserDefaults.standard.set(on, forKey: Self.onKey)
        Log.info("Remote Ready \(on ? "on" : "off")", category: "remote")
        refreshPower()
        evaluate()
    }

    // MARK: - Policy

    func evaluate() {
        guard isOn else {
            stopCaffeinate()
            if lidClosedModeActive { Task { await setDisableSleep(false) } }
            lastMessage = nil
            return
        }
        let thermal = ProcessInfo.processInfo.thermalState
        let hot = thermal == .serious || thermal == .critical
        if power.onAC != false {
            runCaffeinate(["-is"])
            let wantLidMode = helperInstalled && !hot
            if wantLidMode != lidClosedModeActive { Task { await setDisableSleep(wantLidMode) } }
            lastMessage = hot ? "Too hot: the lid-closed mode is off until it cools down." :
                (helperInstalled ? nil : "Closing the lid will sleep the Mac. Install the lid helper to prevent that.")
        } else {
            if lidClosedModeActive { Task { await setDisableSleep(false) } }
            if let percent = power.batteryPercent, percent <= Self.minimumBatteryPercent {
                stopCaffeinate()
                lastMessage = "Battery at \(percent) %: the Mac may sleep now. Connect the charger to stay reachable."
            } else {
                runCaffeinate(["-i"])
                lastMessage = "On battery: the Mac stays awake with the lid open until the battery reaches \(Self.minimumBatteryPercent) %."
            }
        }
    }

    private func runCaffeinate(_ flags: [String]) {
        let arguments = flags + ["-w", String(ProcessInfo.processInfo.processIdentifier)]
        if caffeinate?.isRunning == true, caffeinateArguments == arguments { return }
        stopCaffeinate()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        process.arguments = arguments
        do {
            try process.run()
            caffeinate = process
            caffeinateArguments = arguments
        } catch {
            Log.error("Remote Ready couldn't start caffeinate: \(error.localizedDescription)", category: "remote")
        }
    }

    private func stopCaffeinate() {
        if caffeinate?.isRunning == true { caffeinate?.terminate() }
        caffeinate = nil
        caffeinateArguments = []
    }

    // MARK: - pmset disablesleep

    private func setDisableSleep(_ disable: Bool) async {
        guard !disableSleepInFlight else { return }
        disableSleepInFlight = true
        defer { disableSleepInFlight = false }
        let result = await TailscaleBridge.run("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", disable ? "1" : "0"], timeout: 10)
        if result.status == 0 {
            lidClosedModeActive = disable
            UserDefaults.standard.set(disable, forKey: Self.disableSleepMarkerKey)
            Log.info("pmset disablesleep \(disable ? 1 : 0)", category: "remote")
        } else {
            Log.warning("pmset disablesleep failed: \(result.combined)", category: "remote")
            if disable { helperInstalled = false }
        }
    }

    private static func runPmsetSync(disable: Bool) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        process.arguments = ["-n", "/usr/bin/pmset", "-a", "disablesleep", disable ? "1" : "0"]
        try? process.run()
        process.waitUntilExit()
    }

    func refreshHelperInstalled() async {
        // `sudo -n -l <command>` exits 0 only if that exact command is allowed without a password.
        let result = await TailscaleBridge.run("/usr/bin/sudo", ["-n", "-l", "/usr/bin/pmset", "-a", "disablesleep", "1"], timeout: 10)
        helperInstalled = result.status == 0
    }

    /// Adds a sudoers rule allowing exactly `pmset -a disablesleep 0|1` without a password.
    /// Asks for an administrator password once (standard macOS prompt).
    func installHelper() async -> String? {
        let user = NSUserName()
        guard user.range(of: #"^[A-Za-z0-9_][A-Za-z0-9_.-]*$"#, options: .regularExpression) != nil else {
            return "Your account name has characters the helper can't handle."
        }
        // The rule is written by root into a folder root creates, then checked and installed
        // from there, so nothing running as this user can swap the file in between.
        let rule = "\(user) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1"
        let shell = [
            "d=$(/usr/bin/mktemp -d /private/var/root/notchy-pmset.XXXXXX)",
            "/usr/bin/printf '%s\\n' '\(rule)' > \"$d/rule\"",
            "/usr/sbin/visudo -cf \"$d/rule\" && /usr/bin/install -m 0440 -o root -g wheel \"$d/rule\" '\(Self.sudoersPath)'",
            "r=$?; /bin/rm -rf \"$d\"; exit $r",
        ].joined(separator: "; ")
        let script = "do shell script \"\(shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges with prompt \"Notchy wants to keep your Mac awake with the lid closed while Remote Ready is on. This allows only “pmset -a disablesleep 0/1”.\""
        let result = await TailscaleBridge.run("/usr/bin/osascript", ["-e", script], timeout: 120)
        await refreshHelperInstalled()
        evaluate()
        if result.status != 0 {
            return result.combined.contains("-128") ? "Cancelled." : result.combined
        }
        return helperInstalled ? nil : "The helper was written but sudo doesn't accept it yet."
    }

    func removeHelper() async -> String? {
        if lidClosedModeActive { await setDisableSleep(false) }
        let script = "do shell script \"/bin/rm -f '\(Self.sudoersPath)'\" with administrator privileges"
        let result = await TailscaleBridge.run("/usr/bin/osascript", ["-e", script], timeout: 120)
        await refreshHelperInstalled()
        evaluate()
        return result.status == 0 ? nil : result.combined
    }

    // MARK: - Power

    func refreshPower() {
        var info = PowerInfo()
        if let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() {
            if let type = IOPSGetProvidingPowerSourceType(blob)?.takeUnretainedValue() as String? {
                info.onAC = type == kIOPMACPowerKey
            }
            if let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] {
                for source in list {
                    guard let description = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any],
                          (description[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType else { continue }
                    if let current = description[kIOPSCurrentCapacityKey] as? Int,
                       let max = description[kIOPSMaxCapacityKey] as? Int, max > 0 {
                        info.batteryPercent = current * 100 / max
                    }
                    info.charging = description[kIOPSIsChargingKey] as? Bool
                }
            }
        }
        info.lidClosed = Self.lidClosed()
        if info != power { power = info }
    }

    static func lidClosed() -> Bool? {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return nil }
        defer { IOObjectRelease(root) }
        guard let value = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else { return nil }
        return value as? Bool
    }

    static var thermalDescription: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }
}
