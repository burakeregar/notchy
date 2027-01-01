import CoreText
import Foundation
import Observation
import SwiftTerm
import UIKit

/// Drives one tab's terminal screen: attaches to the Mac, recreates the screen from
/// snapshots, feeds live output, sends keyboard input, and keeps the emulator's grid right
/// for the current size mode.
///
/// - `view` mode: the grid is the Mac's cols×rows; the font shrinks until it fits.
/// - `control` mode: the grid is what fits the phone at `controlFontSize`; changes are sent
///   as `terminal.resize`.
@Observable
final class TerminalController: TerminalViewDelegate, TerminalSink {
    let tabId: UUID
    let connection: MacConnection

    /// "view" or "control", from the latest snapshot; nil before the first one.
    private(set) var mode: String?
    /// "mac" or the device id of the client sizing the tab.
    private(set) var sizeController = "mac"
    private(set) var gridCols = 0
    private(set) var gridRows = 0
    private(set) var hasSnapshot = false
    private(set) var exited = false
    private(set) var isAttached = false
    /// A link the user tapped, shown with its address before opening.
    var pendingLink: URL?

    @ObservationIgnored let terminalView: TerminalView
    @ObservationIgnored let hostView = TerminalHostView()
    @ObservationIgnored private let accessory: KeyAccessoryView
    @ObservationIgnored private var isActive = false
    @ObservationIgnored private var currentFontSize: CGFloat = 0
    @ObservationIgnored private var resizeTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    /// The size the Mac last told us (snapshot) or we last asked for (resize).
    @ObservationIgnored private var serverCols = 0
    @ObservationIgnored private var serverRows = 0

    static let controlFontSize: CGFloat = 11.5
    static let minimumFontSize: CGFloat = 4
    static let maximumViewFontSize: CGFloat = 14

    init(tabId: UUID, connection: MacConnection) {
        self.tabId = tabId
        self.connection = connection
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 320, height: 480),
                                font: UIFont.monospacedSystemFont(ofSize: Self.controlFontSize, weight: .regular))
        terminalView = view
        accessory = KeyAccessoryView(frame: CGRect(x: 0, y: 0, width: 390, height: 44))
        currentFontSize = Self.controlFontSize

        view.nativeBackgroundColor = .black
        view.nativeForegroundColor = UIColor(white: 0.92, alpha: 1)
        view.keyboardAppearance = .dark
        // Taps must not become mouse reports: in view mode any input takes control.
        view.allowMouseReporting = false
        view.optionAsMetaKey = true
        view.terminalDelegate = self
        accessory.terminalView = view
        view.inputAccessoryView = accessory

        hostView.backgroundColor = .black
        hostView.clipsToBounds = true
        hostView.addSubview(view)
        hostView.onLayout = { [weak self] in self?.hostLayoutChanged() }
    }

    var ownDeviceId: String? { connection.pairing?.deviceId }
    var isInControl: Bool { mode == "control" }

    // MARK: Lifecycle

    func activate() {
        isActive = true
        connection.register(self, for: tabId)
        attachIfPossible()
    }

    func deactivate() {
        if isAttached, connection.isReady {
            var message = ClientMessage(type: "terminal.detach")
            message.tab = tabId
            connection.send(message)
        }
        isAttached = false
        isActive = false
        resizeTask?.cancel()
        refreshTask?.cancel()
        connection.unregister(tab: tabId, sink: self)
        _ = terminalView.resignFirstResponder()
    }

    private var hasUsableSize: Bool {
        hostView.bounds.width > 40 && hostView.bounds.height > 40
    }

    private func attachIfPossible(mode requested: String? = nil) {
        guard isActive, connection.isReady, hasUsableSize else { return }
        let grid = phoneGrid()
        var message = ClientMessage(type: "terminal.attach")
        message.tab = tabId
        message.cols = grid.cols
        message.rows = grid.rows
        // After a reconnect keep control if we had it (the Mac waits 10 s before taking it back).
        message.mode = requested ?? (mode == "control" ? "control" : "auto")
        connection.send(message)
        isAttached = true
    }

    func takeControl() {
        let grid = phoneGrid()
        var message = ClientMessage(type: "terminal.takeControl")
        message.tab = tabId
        message.cols = grid.cols
        message.rows = grid.rows
        connection.send(message)
    }

    func releaseControl() {
        var message = ClientMessage(type: "terminal.releaseControl")
        message.tab = tabId
        connection.send(message)
    }

    // MARK: TerminalSink

    func handleSnapshot(_ message: ServerMessage) {
        guard let cols = message.cols, let rows = message.rows, cols > 0, rows > 0 else { return }
        refreshTask?.cancel()
        mode = message.mode ?? "view"
        sizeController = message.controller ?? "mac"
        serverCols = cols
        serverRows = rows
        hasSnapshot = true
        exited = false

        if mode == "control" {
            layoutForControl()
        } else {
            layoutForView(cols: cols, rows: rows)
        }
        terminalView.feed(text: "\u{1b}c")
        terminalView.getTerminal().resize(cols: cols, rows: rows)
        if let data = message.data { terminalView.feed(text: data) }
        gridCols = cols
        gridRows = rows

        // The phone's size may have changed while the snapshot was on its way.
        if mode == "control" { scheduleResize() }
    }

    func handleOutput(_ bytes: Data) {
        terminalView.feed(byteArray: ArraySlice([UInt8](bytes)))
    }

    func handleExited() {
        exited = true
    }

    func connectionReady() {
        isAttached = false
        attachIfPossible()
    }

    func connectionLost() {
        isAttached = false
    }

    // MARK: Layout

    private func hostLayoutChanged() {
        guard hasUsableSize else { return }
        if !hasSnapshot || mode == "control" {
            layoutForControl()
        } else if layoutForView(cols: serverCols, rows: serverRows) {
            // A new font went through SwiftTerm's resize, which soft-resets the terminal's
            // modes. Ask for a fresh snapshot rather than trust the old screen.
            scheduleRefresh()
        }
        if isActive && !isAttached { attachIfPossible() }
    }

    private func layoutForControl() {
        setFrameAndFont(hostView.bounds, fontSize: Self.controlFontSize)
    }

    /// Fits the Mac's grid into the host: the largest font (up to 14 pt) at which both the
    /// columns and the rows fit. Returns whether the font changed.
    @discardableResult
    private func layoutForView(cols: Int, rows: Int) -> Bool {
        guard cols > 0, rows > 0 else { return false }
        let bounds = hostView.bounds
        let reference = cellSize(fontSize: 10)
        var size = min(
            bounds.width / (CGFloat(cols) * reference.width / 10),
            bounds.height / (CGFloat(rows) * reference.height / 10),
            Self.maximumViewFontSize
        )
        size = max(Self.minimumFontSize, (size * 4).rounded(.down) / 4)
        var cell = cellSize(fontSize: size)
        while size > Self.minimumFontSize,
              cell.width * CGFloat(cols) > bounds.width || cell.height * CGFloat(rows) > bounds.height {
            size -= 0.25
            cell = cellSize(fontSize: size)
        }
        let width = cell.width * CGFloat(cols)
        let height = cell.height * CGFloat(rows)
        // Half a point of slack so SwiftTerm's Int(width / cellWidth) lands on cols exactly.
        let frame = CGRect(x: max(0, ((bounds.width - width) / 2).rounded(.down)), y: 0,
                           width: width + 0.5, height: height + 0.5)
        return setFrameAndFont(frame, fontSize: size)
    }

    /// Sets the frame before the font: SwiftTerm's font setter resizes the grid from the
    /// current frame, so this order never passes through a wrong grid size (which would
    /// reflow the buffer).
    @discardableResult
    private func setFrameAndFont(_ frame: CGRect, fontSize: CGFloat) -> Bool {
        if terminalView.frame != frame { terminalView.frame = frame }
        guard fontSize != currentFontSize else { return false }
        currentFontSize = fontSize
        terminalView.font = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        return true
    }

    /// The cell size SwiftTerm computes for a font (see `computeFontDimensions`).
    private func cellSize(fontSize: CGFloat) -> CGSize {
        let font = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let ctFont = font as CTFont
        let height = ceil(CTFontGetAscent(ctFont) + CTFontGetDescent(ctFont) + CTFontGetLeading(ctFont))
        let width = "W".size(withAttributes: [.font: font]).width
        var scale = hostView.traitCollection.displayScale
        if scale <= 0 { scale = 3 }
        return CGSize(width: max(1, ceil(width * scale) / scale), height: max(1, ceil(height * scale) / scale))
    }

    /// The grid that fits the phone at the control font.
    func phoneGrid() -> (cols: Int, rows: Int) {
        let cell = cellSize(fontSize: Self.controlFontSize)
        let bounds = hostView.bounds
        return (max(20, Int(bounds.width / cell.width)), max(5, Int(bounds.height / cell.height)))
    }

    private func scheduleResize() {
        resizeTask?.cancel()
        resizeTask = Task {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, mode == "control", isAttached, connection.isReady, hasUsableSize else { return }
            let grid = phoneGrid()
            guard grid.cols != serverCols || grid.rows != serverRows else { return }
            serverCols = grid.cols
            serverRows = grid.rows
            var message = ClientMessage(type: "terminal.resize")
            message.tab = tabId
            message.cols = grid.cols
            message.rows = grid.rows
            connection.send(message)
        }
    }

    private func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, mode == "view" else { return }
            attachIfPossible(mode: "view")
        }
    }

    // MARK: Input helpers

    func send(_ bytes: [UInt8]) {
        terminalView.send(bytes)
    }

    func send(text: String) {
        terminalView.send(txt: text)
    }

    func sendArrow(_ direction: KeyAccessoryView.Arrow) {
        accessory.sendArrow(direction)
    }

    func toggleKeyboard() {
        if terminalView.isFirstResponder {
            _ = terminalView.resignFirstResponder()
        } else {
            _ = terminalView.becomeFirstResponder()
        }
    }

    func paste() {
        terminalView.paste(nil)
    }

    // MARK: TerminalViewDelegate

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard isAttached else { return }
        connection.sendInput(tab: tabId, bytes: Data(data))
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        if mode == "control" { scheduleResize() }
    }

    func setTerminalTitle(source: TerminalView, title: String) {}

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    func scrolled(source: TerminalView, position: Double) {}

    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard let url = URL(string: link), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return }
        pendingLink = url
    }

    /// OSC 52 from terminal output (text a program printed, maybe from a file or web page)
    /// must not replace the iPhone clipboard behind the user's back, so it's ignored.
    func clipboardCopy(source: TerminalView, content: Data) {}

    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

/// Hosts the terminal view and reports layout changes (rotation, keyboard).
final class TerminalHostView: UIView {
    var onLayout: (() -> Void)?

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }
}
