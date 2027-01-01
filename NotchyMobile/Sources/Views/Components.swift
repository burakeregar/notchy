import SwiftUI

extension RemoteGroup {
    /// The Mac's group colors.
    var swiftUIColor: Color {
        switch color {
        case "blue": .blue
        case "purple": .purple
        case "pink": .pink
        case "red": .red
        case "orange": .orange
        case "yellow": .yellow
        case "cyan": .cyan
        default: .gray
        }
    }
}

extension MacConnection.Phase {
    var label: String {
        switch self {
        case .idle: "Not connected"
        case .connecting: "Connecting…"
        case .authenticating: "Signing in…"
        case .ready: "Connected"
        case .waiting: "Reconnecting…"
        case .locked: "Locked"
        case .revoked: "Pairing removed"
        case .failed: "Stopped"
        }
    }

    var color: Color {
        switch self {
        case .ready: .green
        case .connecting, .authenticating, .waiting: .orange
        case .idle, .locked: .gray
        case .revoked, .failed: .red
        }
    }

    /// The Mac can't be reached (as opposed to locked, revoked or connected).
    var isUnreachable: Bool {
        switch self {
        case .waiting, .idle: true
        default: false
        }
    }
}

extension RemoteMacState {
    /// "Charger · 82 %" or "Battery · 64 %".
    var powerSummary: String? {
        var parts: [String] = []
        if let onACPower { parts.append(onACPower ? "Charger" : "Battery") }
        if let batteryPercent { parts.append("\(batteryPercent) %" + (charging == true ? " charging" : "")) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var powerSymbol: String {
        guard let batteryPercent else { return onACPower == true ? "powerplug.fill" : "bolt.slash" }
        if onACPower == true || charging == true { return "battery.100percent.bolt" }
        switch batteryPercent {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }
}

struct PhaseDot: View {
    var phase: MacConnection.Phase

    var body: some View {
        Circle()
            .fill(phase.color)
            .frame(width: 8, height: 8)
    }
}

/// "3m 12s", "1h 04m".
func formatElapsed(_ seconds: TimeInterval) -> String {
    let total = max(0, Int(seconds))
    let h = total / 3600, m = (total % 3600) / 60, s = total % 60
    if h > 0 { return String(format: "%dh %02dm", h, m) }
    if m > 0 { return String(format: "%dm %02ds", m, s) }
    return "\(s)s"
}

/// Banner for this build's expiry or a newer build on a Mac.
struct BuildBanner: View {
    var body: some View {
        if BuildInfo.expiresSoon, let expiry = BuildInfo.provisioningExpiry {
            let days = BuildInfo.daysUntilExpiry ?? 0
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(days <= 0 ? "This app build expires today" : "This app build expires in \(days) day\(days == 1 ? "" : "s")")
                        .font(.subheadline.weight(.semibold))
                    Text("On \(expiry.formatted(date: .abbreviated, time: .omitted)). Build a new one on the Mac with scripts/build-mobile.sh, then use Update App in a Mac's controls. Safari at the same address keeps working meanwhile.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "clock.badge.exclamationmark")
                    .foregroundStyle(.orange)
            }
        }
    }
}
