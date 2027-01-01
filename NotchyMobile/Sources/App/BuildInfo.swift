import Foundation

/// The running build: version, and when its provisioning profile expires (after which iOS
/// won't launch it).
enum BuildInfo {
    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    static var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
    }

    static var displayVersion: String { "\(version) (\(build))" }

    /// `ExpirationDate` from `embedded.mobileprovision`, a CMS-signed plist. Nil on the
    /// simulator and for App Store builds, which have no profile.
    static let provisioningExpiry: Date? = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex)
        else { return nil }
        let plistData = data.subdata(in: start.lowerBound..<end.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
        else { return nil }
        return plist["ExpirationDate"] as? Date
    }()

    static let expiryWarningDays = 30

    static var daysUntilExpiry: Int? {
        guard let provisioningExpiry else { return nil }
        return Calendar.current.dateComponents([.day], from: Date(), to: provisioningExpiry).day
    }

    static var expiresSoon: Bool {
        guard let days = daysUntilExpiry else { return false }
        return days <= expiryWarningDays
    }

    /// Whether the build the Mac serves (`mac.mobileBuildVersion`) is newer than this one.
    /// Accepts "1.2", "1.2 (202701011200)" or "1.2.202701011200".
    static func isNewer(_ other: String?) -> Bool {
        guard let other, !other.isEmpty else { return false }
        let mine = normalized(version: version, build: build)
        let theirs: [Int]
        if let open = other.firstIndex(of: "("), let close = other.lastIndex(of: ")"), open < close {
            let v = other[..<open].trimmingCharacters(in: .whitespaces)
            let b = other[other.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
            theirs = normalized(version: v, build: b)
        } else {
            theirs = numbers(other)
            // Without a build number only the version can be compared.
            return compare(theirs, numbers(version)) == .orderedDescending
        }
        return compare(theirs, mine) == .orderedDescending
    }

    private static func normalized(version: String, build: String) -> [Int] {
        var v = numbers(version)
        while v.count < 3 { v.append(0) }
        return v + numbers(build)
    }

    private static func numbers(_ text: String) -> [Int] {
        text.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
    }

    private static func compare(_ a: [Int], _ b: [Int]) -> ComparisonResult {
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x < y ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }
}
