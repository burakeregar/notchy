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
    /// False while the user has scrolled up to read: new output then leaves the view where
    /// it is (SwiftTerm would move it to the bottom on every line), and "Jump to Bottom"
    /// shows.
    private(set) var followsOutput = true
    /// An image is on its way to the Mac.
    private(set) var sendingImage = false
    /// What happened to the last image, shown for a few seconds.
    private(set) var imageNotice: String?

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
    @ObservationIgnored private let scrollObserver = TerminalScrollObserver()
    @ObservationIgnored private var isFeeding = false
    /// How many lines have been dropped off the top of the scrollback so far (SwiftTerm's
    /// internal `linesTop`, found by probing), so a reading position survives them.
    @ObservationIgnored private var knownLinesTop = 0
    @ObservationIgnored private var imageTimeout: Task<Void, Never>?
    #if DEBUG
    @ObservationIgnored private var debugScrolled = false
    #endif
    @ObservationIgnored private var imageNoticeTask: Task<Void, Never>?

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
        // SwiftTerm keeps 500 lines by default; one Claude Code reply can be longer, and a
        // reading position only holds while its text is still there.
        view.getTerminal().changeScrollback(5_000)
        // SwiftTerm doesn't use its scroll view's delegate; this tells the user's own scrolls.
        view.delegate = scrollObserver
        scrollObserver.onUserScroll = { [weak self] in self?.userScrolled() }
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
        isFeeding = true
        terminalView.feed(text: "\u{1b}c")
        terminalView.getTerminal().resize(cols: cols, rows: rows)
        if let data = message.data { terminalView.feed(text: data) }
        isFeeding = false
        gridCols = cols
        gridRows = rows
        // A snapshot redraws everything, so there's no old position to keep.
        knownLinesTop = 0
        followsOutput = true

        // The phone's size may have changed while the snapshot was on its way.
        if mode == "control" { scheduleResize() }
        #if DEBUG
        // -debugReadAt N: 4 seconds after the first snapshot, scroll to line N as if the user
        // dragged there (for testing the reading position while output streams).
        let args = ProcessInfo.processInfo.arguments
        // -debugAttachImage: sends a generated 3000×2000 image 2 seconds after the snapshot.
        if !debugScrolled, args.contains("-debugAttachImage") {
            debugScrolled = true
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                let image = UIGraphicsImageRenderer(size: CGSize(width: 3000, height: 2000), format: {
                    let format = UIGraphicsImageRendererFormat(); format.scale = 1; return format
                }()).image { context in
                    UIColor.systemTeal.setFill(); context.fill(CGRect(x: 0, y: 0, width: 3000, height: 2000))
                    ("Notchy test image" as NSString).draw(at: CGPoint(x: 200, y: 800), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 200)])
                }
                self?.attachImage(image)
            }
        }
        if !debugScrolled, let index = args.firstIndex(of: "-debugReadAt"), index + 1 < args.count, let line = Int(args[index + 1]) {
            debugScrolled = true
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(4))
                guard let self else { return }
                self.terminalView.contentOffset = CGPoint(x: 0, y: CGFloat(line) * self.lineHeight)
                self.userScrolled()
            }
        }
        #endif
    }

    func handleOutput(_ bytes: Data) {
        let anchor = readingAnchor()
        isFeeding = true
        terminalView.feed(byteArray: ArraySlice([UInt8](bytes)))
        if let anchor { restoreReadingPosition(anchor) }
        isFeeding = false
    }

    // MARK: Reading position

    /// SwiftTerm's row height for the current font (the content is one row per line).
    private var lineHeight: CGFloat {
        cellSize(fontSize: currentFontSize).height
    }

    /// The offset SwiftTerm scrolls to: the last screenful.
    private var bottomOffset: CGFloat {
        max(0, terminalView.contentSize.height - CGFloat(terminalView.getTerminal().rows) * lineHeight)
    }

    private func userScrolled() {
        guard !isFeeding, lineHeight > 0 else { return }
        let atBottom = terminalView.contentOffset.y >= bottomOffset - lineHeight / 2
        if followsOutput != atBottom { followsOutput = atBottom }
    }

    private func linesTop() -> Int {
        let terminal = terminalView.getTerminal()
        if terminal.getScrollInvariantLine(row: knownLinesTop) == nil {
            if terminal.getScrollInvariantLine(row: 0) != nil {
                knownLinesTop = 0 // cleared or reset
            } else {
                // Lines were dropped off the top; at least a screenful is always left.
                var row = knownLinesTop + 1
                while terminal.getScrollInvariantLine(row: row) == nil, row < knownLinesTop + 1_000_000 { row += 1 }
                knownLinesTop = row
            }
        } else if knownLinesTop > 0, terminal.getScrollInvariantLine(row: knownLinesTop - 1) != nil {
            // Reset and grown again since the last look: scan from the start.
            var row = 0
            while terminal.getScrollInvariantLine(row: row) == nil, row < 1_000_000 { row += 1 }
            knownLinesTop = row
        }
        return knownLinesTop
    }

    /// The top of the view in lines from the start of everything printed, so it stays valid
    /// when old lines are dropped from the scrollback. Nil while following the output.
    private func readingAnchor() -> Double? {
        guard !followsOutput, lineHeight > 0 else { return nil }
        return Double(terminalView.contentOffset.y / lineHeight) + Double(linesTop())
    }

    private func restoreReadingPosition(_ anchor: Double) {
        let terminal = terminalView.getTerminal()
        let top = linesTop()
        // The text being read is gone (Claude Code cleared and redrew the screen): follow
        // the output again.
        guard lineHeight > 0, terminal.getScrollInvariantLine(row: max(Int(anchor), top) + terminal.rows - 1) != nil else {
            followsOutput = true
            return
        }
        let offset = min(max(0, CGFloat(anchor - Double(top)) * lineHeight), bottomOffset)
        if abs(terminalView.contentOffset.y - offset) > 0.5 {
            terminalView.contentOffset = CGPoint(x: terminalView.contentOffset.x, y: offset)
        }
    }

    func jumpToBottom() {
        followsOutput = true
        isFeeding = true
        terminalView.contentOffset = CGPoint(x: 0, y: bottomOffset)
        isFeeding = false
    }

    func handleExited() {
        exited = true
    }

    // MARK: Images

    /// Sends an image to the Mac, which saves it and pastes its path into the prompt; Claude
    /// Code attaches a pasted image path. Resized to at most 2400 pixels on the long side
    /// and sent as JPEG, which keeps a screenshot readable and small on a weak connection.
    func attachImage(_ image: UIImage) {
        guard !sendingImage else { return }
        guard connection.canWrite else { return showImageNotice("This iPhone is paired as view-only.") }
        guard isAttached, connection.isReady else { return showImageNotice("Not connected to the Mac.") }
        guard let data = Self.jpegData(image) else { return showImageNotice("Couldn't read that image.") }
        var message = ClientMessage(type: "terminal.image")
        message.tab = tabId
        message.image = data.base64EncodedString()
        sendingImage = true
        imageNotice = nil
        connection.send(message)
        imageTimeout?.cancel()
        imageTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(45))
            guard !Task.isCancelled, let self, self.sendingImage else { return }
            self.sendingImage = false
            self.showImageNotice("The Mac didn't confirm the image. Update Notchy on the Mac if this keeps happening.")
        }
    }

    /// An image copied on the iPhone (a screenshot's Copy, say).
    func attachPastedImage() {
        guard let image = UIPasteboard.general.image else {
            return showImageNotice("There's no image on the clipboard.")
        }
        attachImage(image)
    }

    func handleImageResult(error: String?) {
        guard sendingImage else { return }
        sendingImage = false
        imageTimeout?.cancel()
        showImageNotice(error ?? "Image added to the prompt.")
    }

    func showImageNotice(_ text: String) {
        imageNotice = text
        imageNoticeTask?.cancel()
        imageNoticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.imageNotice = nil
        }
    }

    private static func jpegData(_ image: UIImage) -> Data? {
        let longSide = max(image.size.width * image.scale, image.size.height * image.scale)
        guard longSide > 0 else { return nil }
        let factor = min(1, 2400 / longSide)
        let size = CGSize(width: (image.size.width * image.scale * factor).rounded(),
                          height: (image.size.height * image.scale * factor).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        // The Mac accepts up to 8 MB per message, base64 included.
        for quality in [0.85, 0.7, 0.5] {
            if let data = resized.jpegData(compressionQuality: quality), data.count < 5_000_000 { return data }
        }
        return nil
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
        // Typing means you're back at the prompt.
        if !followsOutput { jumpToBottom() }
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

/// Reports scrolls the user makes (dragging, or the glide after it), not the ones SwiftTerm
/// makes when output arrives.
final class TerminalScrollObserver: NSObject, UIScrollViewDelegate {
    var onUserScroll: (() -> Void)?

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating { onUserScroll?() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { onUserScroll?() }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { onUserScroll?() }
    }

    /// The status bar tap scrolls to the top: that's reading too.
    func scrollViewDidScrollToTop(_ scrollView: UIScrollView) { onUserScroll?() }
}

/// Hosts the terminal view and reports layout changes (rotation, keyboard).
final class TerminalHostView: UIView {
    var onLayout: (() -> Void)?

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }
}
