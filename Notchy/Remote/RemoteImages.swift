import Foundation

/// Images sent from the iPhone app for a Claude Code prompt. Each is saved as a file that
/// only this user can read, and its path is pasted into the tab: Claude Code turns a pasted
/// image path into an attachment (and reads the file anyway if it doesn't).
nonisolated enum RemoteImages {
    /// Kept for a week, long enough for Claude Code to read the file again when a
    /// conversation is resumed.
    static let maxAge: TimeInterval = 7 * 24 * 60 * 60

    static var directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Notchy/Images", isDirectory: true)
    }

    /// "jpg" or "png" from the file's first bytes; nil for anything else, which is refused.
    static func fileExtension(of data: Data) -> String? {
        if data.starts(with: [0xFF, 0xD8, 0xFF]) { return "jpg" }
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return "png" }
        return nil
    }

    /// Writes the image and returns its path. Removes images older than `maxAge` first.
    static func save(_ data: Data, fileExtension: String) throws -> URL {
        let manager = FileManager.default
        let folder = directory
        try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        removeOld(in: folder)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let suffix = UUID().uuidString.prefix(6).lowercased()
        let url = folder.appendingPathComponent("iphone-\(formatter.string(from: Date()))-\(suffix).\(fileExtension)")
        guard manager.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return url
    }

    /// The path as a terminal pastes a dropped file: spaces and other shell characters
    /// escaped with a backslash.
    static func pasteText(for path: String) -> String {
        var text = ""
        for character in path {
            if " \\'\"()[]{}&;|<>*?$`!#~".contains(character) { text.append("\\") }
            text.append(character)
        }
        return text
    }

    private static func removeOld(in folder: URL) {
        let manager = FileManager.default
        guard let files = try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let cutoff = Date().addingTimeInterval(-maxAge)
        for file in files {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if modified < cutoff { try? manager.removeItem(at: file) }
        }
    }
}
