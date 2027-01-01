import CoreMedia
import Foundation
import Observation

/// The Mac's screen on this phone: asks the Mac to stream, decodes what arrives, and sends
/// pointer and keyboard input back. One per screen view; registered with the connection.
@Observable
final class ScreenSession: ScreenSink {
    enum Phase: Equatable {
        case idle
        case starting
        case streaming
        /// The Mac ended it, or it couldn't start. `code` is the Mac's reason.
        case stopped(code: String, message: String)
        /// The connection dropped; restarts when it's back.
        case paused
    }

    enum Quality: String, CaseIterable, Identifiable {
        case sharp, balanced, saver
        var id: String { rawValue }
        var label: String {
            switch self {
            case .sharp: "Sharp"
            case .balanced: "Balanced"
            case .saver: "Data Saver"
            }
        }
        var detail: String {
            switch self {
            case .sharp: "Full detail, for Wi-Fi"
            case .balanced: "Good on most connections"
            case .saver: "Smaller and smoother on mobile data"
            }
        }
        var maxWidth: Int { switch self { case .sharp: 2560; case .balanced: 1920; case .saver: 1280 } }
        var fps: Int { switch self { case .sharp: 30; case .balanced: 30; case .saver: 20 } }
        var bitrate: Int { switch self { case .sharp: 12000; case .balanced: 6000; case .saver: 1500 } }
    }

    let connection: MacConnection
    private(set) var phase: Phase = .idle
    private(set) var info: RemoteScreenInfo?
    private(set) var state: RemoteScreenState?
    /// A short message from the Mac (missing permission for input and the like).
    var notice: String?
    var quality: Quality {
        didSet {
            UserDefaults.standard.set(quality.rawValue, forKey: Self.qualityKey)
            if phase == .streaming || phase == .starting { requestStream() }
        }
    }
    /// The window switcher's list: running apps, most recently used first.
    private(set) var apps: [RemoteApp] = []
    private(set) var loadingWindows = false
    /// Modifier keys latched from the key bar for the next key or click.
    var stickyModifiers: Set<String> = []

    /// Set by the view: shows a decoded frame, returns false when the renderer failed.
    @ObservationIgnored var display: ((CMSampleBuffer) -> Bool)?
    /// Set by the view: drop what's shown (the format changed).
    @ObservationIgnored var flushDisplay: (() -> Void)?

    @ObservationIgnored private let decoder = ScreenDecoder()
    @ObservationIgnored private var wantsStream = false
    @ObservationIgnored private var lastKeyframeRequest = Date.distantPast
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    #if DEBUG
    @ObservationIgnored private var selfTestSent = false
    #endif

    private static let qualityKey = "screenQuality"

    init(connection: MacConnection) {
        self.connection = connection
        quality = Quality(rawValue: UserDefaults.standard.string(forKey: Self.qualityKey) ?? "") ?? .balanced
    }

    // MARK: Control

    func start() {
        wantsStream = true
        connection.screenSink = self
        if connection.isReady {
            requestStream()
        } else {
            phase = .paused
        }
    }

    func stop() {
        wantsStream = false
        if connection.isReady, phase == .streaming || phase == .starting {
            connection.send(ClientMessage(type: "screen.stop"))
        }
        if connection.screenSink === self { connection.screenSink = nil }
        phase = .idle
        decoder.reset()
    }

    private func requestStream() {
        phase = .starting
        var message = ClientMessage(type: "screen.start")
        message.maxWidth = quality.maxWidth
        message.fps = quality.fps
        message.bitrate = quality.bitrate
        connection.send(message)
    }

    func requestKeyframe() {
        let now = Date()
        guard now.timeIntervalSince(lastKeyframeRequest) > 0.5 else { return }
        lastKeyframeRequest = now
        connection.send(ClientMessage(type: "screen.keyframe"))
    }

    // MARK: Window switcher

    func requestWindows() {
        guard phase == .streaming else { return }
        loadingWindows = true
        connection.send(ClientMessage(type: "windows.list"))
    }

    func focus(_ window: RemoteWindow) {
        var message = ClientMessage(type: "windows.focus")
        message.windowId = window.id
        sendSwitcher(message)
    }

    func focus(_ app: RemoteApp) {
        var message = ClientMessage(type: "windows.focus")
        message.pid = app.pid
        sendSwitcher(message)
    }

    /// missionControl, showDesktop or appWindows.
    func perform(_ action: String) {
        var message = ClientMessage(type: "screen.action")
        message.action = action
        sendSwitcher(message)
    }

    private func sendSwitcher(_ message: ClientMessage) {
        guard phase == .streaming, connection.canWrite else { return }
        connection.send(message)
    }

    // MARK: Input

    /// A point in the picture as fractions of its width and height.
    func click(at point: CGPoint, right: Bool = false, count: Int = 1) {
        var input = RemoteScreenInput(kind: "click")
        input.x = point.x
        input.y = point.y
        input.button = right ? "right" : "left"
        input.clickCount = count
        input.modifiers = takeModifiers()
        send(input)
    }

    func press(_ down: Bool, at point: CGPoint) {
        var input = RemoteScreenInput(kind: down ? "down" : "up")
        input.x = point.x
        input.y = point.y
        if down { input.modifiers = takeModifiers() }
        send(input)
    }

    func move(to point: CGPoint) {
        var input = RemoteScreenInput(kind: "move")
        input.x = point.x
        input.y = point.y
        send(input)
    }

    /// `dx`, `dy`: finger movement in Mac points (content follows the finger).
    func scroll(at point: CGPoint, dx: Double, dy: Double) {
        var input = RemoteScreenInput(kind: "scroll")
        input.x = point.x
        input.y = point.y
        input.dx = dx
        input.dy = dy
        send(input)
    }

    func key(_ name: String) {
        var input = RemoteScreenInput(kind: "key")
        input.key = name
        input.modifiers = takeModifiers()
        send(input)
    }

    /// A fixed shortcut from the key bar (⌘C and the like), whatever is latched.
    func key(_ name: String, modifiers: [String]) {
        var input = RemoteScreenInput(kind: "key")
        input.key = name
        input.modifiers = modifiers
        send(input)
    }

    /// Text from the keyboard. A single character with a latched modifier is a shortcut.
    func type(_ text: String) {
        if text == "\n" {
            key("return")
        } else if !stickyModifiers.isEmpty, text.count == 1 {
            key(text)
        } else {
            var input = RemoteScreenInput(kind: "text")
            input.text = text
            send(input)
        }
    }

    func toggleModifier(_ name: String) {
        if stickyModifiers.contains(name) { stickyModifiers.remove(name) } else { stickyModifiers.insert(name) }
    }

    private func takeModifiers() -> [String]? {
        guard !stickyModifiers.isEmpty else { return nil }
        let names = Array(stickyModifiers)
        stickyModifiers.removeAll()
        return names
    }

    private func send(_ input: RemoteScreenInput) {
        guard phase == .streaming, connection.canWrite else { return }
        connection.sendScreenInput(input)
    }

    private func showNotice(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            notice = nil
        }
    }

    // MARK: ScreenSink

    func screenMessage(_ message: ServerMessage) {
        switch message.type {
        case "screen.started":
            guard wantsStream else { return }
            info = message.screen
            decoder.reset()
            flushDisplay?()
            phase = .streaming
        case "screen.state":
            state = message.screenState
        case "windows":
            apps = message.apps ?? []
            loadingWindows = false
        case "screen.stopped":
            phase = .stopped(code: message.code ?? "", message: message.message ?? "Screen sharing ended.")
            decoder.reset()
        default:
            break
        }
    }

    func screenPayload(_ payload: Data) {
        guard wantsStream else { return }
        switch decoder.handle(payload) {
        case .sample(let sample):
            if display?(sample) == false {
                decoder.waitForKeyframe()
                requestKeyframe()
            }
            #if DEBUG
            // -screenSelfTest: one click once the picture shows, to check input end to end.
            if !selfTestSent, ProcessInfo.processInfo.arguments.contains("-screenSelfTest") {
                selfTestSent = true
                click(at: CGPoint(x: 0.25, y: 0.75))
            }
            #endif
        case .needKeyframe:
            requestKeyframe()
        case .nothing:
            break
        }
    }

    func screenError(code: String, message: String) {
        switch code {
        case "screen_permission", "screen_error", "screen_unavailable", "screen_unsupported":
            phase = .stopped(code: code, message: message)
        case "screen_window_gone":
            showNotice(message)
            requestWindows()
        default:
            loadingWindows = false
            showNotice(message)
        }
    }

    func connectionReady() {
        guard wantsStream else { return }
        decoder.reset()
        requestStream()
    }

    func connectionLost() {
        guard wantsStream else { return }
        phase = .paused
    }
}
