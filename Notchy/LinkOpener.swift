import AppKit
import SwiftTerm
import UniformTypeIdentifiers

/// Opens what the user clicked in a terminal.
///
/// SwiftTerm reports two kinds of links: explicit hyperlinks (OSC 8), which carry a
/// URL, and text it recognizes itself, which is either a URL or a bare file path
/// such as `/tmp/shot.png`, `~/notes.md` or `Notchy/SessionStore.swift:120`. Its
/// default handler passes all of them to `URL(string:)`; a bare path becomes a URL
/// without a scheme, which Finder refuses with "The application can't be opened. -50".
enum LinkOpener {
    enum Target: Equatable {
        case url(URL)
        /// An existing file or folder, as an absolute path.
        case file(String)
    }

    /// - Parameters:
    ///   - directory: what relative paths are relative to (the tab's working directory).
    ///   - commandClick: the alternative action. For a file: show it selected in Finder
    ///     instead of opening it. For a web link: ask which browser to open it in.
    ///   - view: where the browser menu appears.
    static func open(_ link: String, relativeTo directory: String?, commandClick: Bool = false, in view: NSView? = nil) {
        guard let target = resolve(link, relativeTo: directory) else {
            Log.info("Clicked link doesn't lead anywhere: \(link)", category: "links")
            NSSound.beep()
            return
        }
        switch target {
        case .url(let url):
            if commandClick, let view, BrowserMenu.shared.show(for: url, in: view) {
                return
            }
            NSWorkspace.shared.open(url)
        case .file(let path):
            let url = URL(fileURLWithPath: path)
            // Text printed in a terminal shouldn't be able to start a program with
            // one click: show apps and scripts in Finder instead of running them.
            if commandClick || runsWhenOpened(url) || !NSWorkspace.shared.open(url) {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }
    }

    static func resolve(_ link: String, relativeTo directory: String?, fileExists: (String) -> Bool = FileManager.default.fileExists(atPath:)) -> Target? {
        let text = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        var path = text
        if hasURLScheme(text) {
            guard let url = URL(string: text) else { return nil }
            guard url.isFileURL else { return .url(url) }
            // file://some-host/Users/... names a local file too; only the path matters.
            path = url.path
        }

        for candidate in pathCandidates(for: path) {
            var full = (candidate as NSString).expandingTildeInPath
            if !full.hasPrefix("/") {
                guard let directory else { continue }
                full = (directory as NSString).appendingPathComponent(full)
            }
            full = (full as NSString).standardizingPath
            if fileExists(full) {
                return .file(full)
            }
        }
        for candidate in pathCandidates(for: path) {
            var full = (candidate as NSString).expandingTildeInPath
            if !full.hasPrefix("/") {
                guard let directory else { continue }
                full = (directory as NSString).appendingPathComponent(full)
            }
            if let match = shortenedNameMatch(full) {
                return .file(match)
            }
        }
        return webAddress(text)
    }

    /// A web address written without its scheme, such as `example.app/r/CODE` or
    /// `localhost:3000/admin`, as Claude often prints them. Only tried once no file
    /// matched. The host must be lowercase, so `Notchy.app/Contents` stays a path.
    static func webAddress(_ text: String) -> Target? {
        var trimmed = Substring(text)
        while let first = trimmed.first, "'\"`([<".contains(first) { trimmed.removeFirst() }
        while let last = trimmed.last, "'\"`)]>,;.".contains(last) { trimmed.removeLast() }
        let address = String(trimmed)
        let local = #"^(localhost|127\.0\.0\.1)(:\d+)?(/\S*)?$"#
        let domain = #"^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}(:\d+)?(/\S*)?$"#
        if address.range(of: local, options: .regularExpression) != nil {
            return URL(string: "http://" + address).map(Target.url)
        }
        if address.range(of: domain, options: .regularExpression) != nil {
            return URL(string: "https://" + address).map(Target.url)
        }
        return nil
    }

    /// Claude shortens long file names when it mentions them, as in `client_secret_5359-…json`,
    /// `-....json` or `-*.json`. This finds the file such a name stands for: the one in its
    /// folder that starts and ends the same way, or the newest if several do.
    static func shortenedNameMatch(_ path: String) -> String? {
        let folder = ((path as NSString).deletingLastPathComponent as NSString).standardizingPath
        let name = (path as NSString).lastPathComponent
        guard let gap = ["…", "...", "*"].lazy.compactMap({ name.range(of: $0) }).first else { return nil }
        let prefix = String(name[..<gap.lowerBound])
        // In "x-....json" the first three dots are the gap, and ".json" is what follows.
        let suffix = String(name[gap.upperBound...])
        // Too little left to tell one file from another.
        guard prefix.count + suffix.count >= 4, !suffix.contains("/"),
              let entries = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return nil }
        let matches = entries.filter {
            $0.count > prefix.count + suffix.count && $0.hasPrefix(prefix) && $0.hasSuffix(suffix)
        }
        func modified(_ entry: String) -> Date {
            let attributes = try? FileManager.default.attributesOfItem(atPath: (folder as NSString).appendingPathComponent(entry))
            return attributes?[.modificationDate] as? Date ?? .distantPast
        }
        guard let newest = matches.max(by: { modified($0) < modified($1) }) else { return nil }
        return (folder as NSString).appendingPathComponent(newest)
    }

    /// The path as written, then without what often trails a path in program output:
    /// a `:line` or `:line:column` position, and closing punctuation.
    private static func pathCandidates(for path: String) -> [String] {
        var candidates = [path]
        func add(_ candidate: String) {
            if !candidate.isEmpty && !candidates.contains(candidate) { candidates.append(candidate) }
        }
        // Quotes and brackets around the path, and sentence punctuation after it. Leading
        // dots stay: they are part of `./x` and `../x`.
        var trimmed = Substring(path)
        while let first = trimmed.first, "'\"`([<".contains(first) { trimmed.removeFirst() }
        while let last = trimmed.last, "'\"`)]>,;.".contains(last) { trimmed.removeLast() }
        add(String(trimmed))
        for base in [path, String(trimmed)] {
            if let range = base.range(of: #"(:\d+){1,2}:?$"#, options: .regularExpression) {
                add(String(base[..<range.lowerBound]))
            }
        }
        return candidates
    }

    /// True for `https://…`, `mailto:…` and the like, but not for `main.swift:12` or
    /// `localhost:3000/x`, which `URL(string:)` would also read as "scheme:rest".
    private static func hasURLScheme(_ text: String) -> Bool {
        if text.range(of: #"^[A-Za-z][A-Za-z0-9+.\-]*://"#, options: .regularExpression) != nil {
            return true
        }
        let lowercased = text.lowercased()
        return ["file:", "mailto:", "tel:", "magnet:", "news:", "ssh:"].contains { lowercased.hasPrefix($0) }
    }

    private static func runsWhenOpened(_ url: URL) -> Bool {
        guard let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType else { return false }
        return [UTType.application, .executable, .script].contains { type.conforms(to: $0) }
    }
}

/// The "open this link in…" menu shown for a Command-click on a web link.
final class BrowserMenu: NSObject {
    static let shared = BrowserMenu()

    private struct Choice {
        let link: URL
        let application: URL
    }

    /// The installed browsers, the default one first.
    ///
    /// Asking who opens `https` alone also returns apps that merely register the
    /// scheme (iTerm does, and it lists HTML documents too), so `isBrowser` looks for
    /// what only browsers declare. Copies inside caches (test browsers downloaded by
    /// tools) are left out.
    static func browsers(for url: URL) -> [URL] {
        let workspace = NSWorkspace.shared
        let defaultApp = workspace.urlForApplication(toOpen: url)
        var seen = Set<String>()
        var result: [URL] = []
        for app in [defaultApp].compactMap({ $0 }) + workspace.urlsForApplications(toOpen: url) {
            guard let bundle = Bundle(url: app), let id = bundle.bundleIdentifier,
                  app == defaultApp || isBrowser(bundle),
                  !app.path.contains("/Library/Caches/"),
                  seen.insert(id).inserted else { continue }
            result.append(app)
        }
        return result
    }

    /// Browsers say they continue web browsing from other devices (Handoff) or
    /// register for `file:` links; other apps that accept web links do neither.
    private static func isBrowser(_ bundle: Bundle) -> Bool {
        let info = bundle.infoDictionary ?? [:]
        let activities = info["NSUserActivityTypes"] as? [String] ?? []
        let urlTypes = info["CFBundleURLTypes"] as? [[String: Any]] ?? []
        let schemes = urlTypes.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }.map { $0.lowercased() }
        return activities.contains("NSUserActivityTypeBrowsingWeb") || schemes.contains("file")
    }

    /// Shows the menu under the mouse. Returns false when there is nothing to choose
    /// between, so the caller just opens the link.
    func show(for url: URL, in view: NSView) -> Bool {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return false }
        let browsers = Self.browsers(for: url)
        guard browsers.count > 1 else { return false }

        let menu = NSMenu()
        menu.autoenablesItems = false
        let header = NSMenuItem(title: "Open Link In", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        for (index, app) in browsers.enumerated() {
            let name = FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
            let item = NSMenuItem(title: index == 0 ? "\(name) (default)" : name, action: #selector(open(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = Choice(link: url, application: app)
            let icon = NSWorkspace.shared.icon(forFile: app.path)
            icon.size = NSSize(width: 16, height: 16)
            item.image = icon
            menu.addItem(item)
        }

        let location: NSPoint
        if let event = NSApp.currentEvent, event.window === view.window {
            location = view.convert(event.locationInWindow, from: nil)
        } else if let window = view.window {
            location = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        } else {
            return false
        }
        menu.popUp(positioning: nil, at: location, in: view)
        return true
    }

    @objc private func open(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? Choice else { return }
        NSWorkspace.shared.open([choice.link], withApplicationAt: choice.application, configuration: NSWorkspace.OpenConfiguration())
    }
}

/// Stands in as a terminal view's delegate so link clicks reach `LinkOpener`.
///
/// `LocalProcessTerminalView` is its own delegate and takes SwiftTerm's default
/// `requestOpenLink`, which a subclass can't replace (it's a protocol extension
/// method, not a class member). Everything else is handed back to the view.
final class TerminalLinkDelegate: TerminalViewDelegate {
    private weak var view: ClickThroughTerminalView?

    init(view: ClickThroughTerminalView) {
        self.view = view
    }

    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        view?.linkClicked(link)
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        view?.sizeChanged(source: source, newCols: newCols, newRows: newRows)
    }

    func setTerminalTitle(source: TerminalView, title: String) {
        view?.setTerminalTitle(source: source, title: title)
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        view?.hostCurrentDirectoryUpdate(source: source, directory: directory)
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        view?.send(source: source, data: data)
    }

    func scrolled(source: TerminalView, position: Double) {
        view?.scrolled(source: source, position: position)
    }

    func bell(source: TerminalView) {
        view?.bell(source: source)
    }

    func clipboardCopy(source: TerminalView, content: Data) {
        view?.clipboardCopy(source: source, content: content)
    }

    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {
        view?.iTermContent(source: source, content: content)
    }

    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {
        view?.rangeChanged(source: source, startY: startY, endY: endY)
    }
}
