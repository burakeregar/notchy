import AppKit
import CoreMedia
import IOKit.pwr_mgt
@preconcurrency import ScreenCaptureKit
import VideoToolbox

/// Streams the main display to remote viewers as H.264 and posts their clicks and keys
/// (`RemoteScreenSource`). ScreenCaptureKit captures only when the screen changes; the
/// hardware encoder runs in low-latency mode, and a keyframe is made whenever a viewer
/// joins or falls behind. Needs the Screen Recording permission to see, Accessibility to
/// control. It can't unlock a locked Mac: macOS ignores synthetic input on the lock screen.
final class ScreenShare: NSObject, RemoteScreenSource {
    weak var server: RemoteServer?

    private struct Settings: Equatable {
        var maxWidth: Int
        var fps: Int
        var bitrate: Int
    }

    private var stream: SCStream?
    private var output: ScreenStreamOutput?
    private var settings: Settings?
    private var starting = false
    private var displayID = CGMainDisplayID()
    private var displayAssertion: IOPMAssertionID = 0
    private let input = ScreenInput()
    private let switcher = WindowSwitcher()
    private let indicator = ScreenShareIndicator()

    override init() {
        super.init()
        indicator.onStop = { [weak self] in self?.server?.stopScreenSharing() }
    }

    // MARK: RemoteScreenSource

    func startScreen(maxWidth: Int, fps: Int, bitrate: Int) {
        let wanted = Settings(maxWidth: maxWidth, fps: fps, bitrate: bitrate)
        if stream != nil || starting {
            guard wanted != settings else { return }
            // Same size: change the bitrate in place. Another size needs a new stream.
            if let current = settings, current.maxWidth == wanted.maxWidth, current.fps == wanted.fps {
                settings = wanted
                output?.setBitrate(bitrate)
                return
            }
            tearDown()
        }
        settings = wanted
        guard CGPreflightScreenCaptureAccess() else {
            server?.screenStopped(code: "screen_permission",
                                  message: "Notchy needs the Screen Recording permission. On the Mac: System Settings → Privacy & Security → Screen & System Audio Recording → Notchy.")
            return
        }
        starting = true
        wakeDisplay()
        // A virtual display added a moment ago isn't in ScreenCaptureKit's list yet.
        let delay = RemoteDisplay.shared.settleDelay
        Task {
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            await self.beginCapture(wanted)
        }
    }

    func stopScreen() {
        tearDown()
        settings = nil
    }

    func requestKeyframe() {
        output?.requestKeyframe()
    }

    func injectScreenInput(_ event: RemoteScreenInput) -> (code: String, message: String)? {
        guard AXIsProcessTrusted() else {
            return ("screen_accessibility", "To click and type, Notchy needs the Accessibility permission. On the Mac: System Settings → Privacy & Security → Accessibility → Notchy.")
        }
        input.post(event, displayBounds: CGDisplayBounds(displayID))
        return nil
    }

    var screenLocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (session["CGSSessionScreenIsLocked"] as? Bool) == true
            || (session["CGSSessionScreenIsLocked"] as? Int) == 1
    }

    var canControlScreen: Bool { AXIsProcessTrusted() }

    func screenViewersChanged(_ names: [String]) {
        indicator.update(viewers: names)
    }

    func setDisplayWanted(_ wanted: Bool) {
        RemoteDisplay.shared.setWanted(wanted)
    }

    func listWindows() -> [RemoteApp] { switcher.list() }

    func focus(windowId: String?, pid: Int32?) -> (code: String, message: String)? {
        switcher.focus(windowId: windowId, pid: pid)
    }

    func performScreenAction(_ action: String) -> (code: String, message: String)? {
        switcher.perform(action)
    }

    // MARK: Capture

    private func beginCapture(_ wanted: Settings) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard settings == wanted, starting else { return }
            let mainID = CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
                fail("screen_error", "No display to share.")
                return
            }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let scale = Double(filter.pointPixelScale)
            let pixelWidth = Double(display.width) * scale
            let width = Self.even(min(pixelWidth, Double(wanted.maxWidth)))
            let height = Self.even(Double(width) * Double(display.height) / Double(display.width))

            let configuration = SCStreamConfiguration()
            configuration.width = width
            configuration.height = height
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(wanted.fps))
            configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            configuration.showsCursor = true
            configuration.queueDepth = 5
            configuration.capturesAudio = false

            let info = RemoteScreenInfo(width: width, height: height,
                                        pointWidth: Double(display.width), pointHeight: Double(display.height),
                                        displayName: NSScreen.screens.first { $0.displayID == display.displayID }?.localizedName)
            guard let output = ScreenStreamOutput(width: width, height: height, fps: wanted.fps, bitrate: wanted.bitrate) else {
                fail("screen_error", "The video encoder couldn't start.")
                return
            }
            output.onParameterSets = { [weak self] sets in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.server?.screenStarted(info, parameterSets: sets) } }
            }
            output.onFrame = { [weak self] data, keyframe, time in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.server?.screenFrame(data, keyframe: keyframe, time: time) } }
            }
            let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: output.queue)
            try await stream.startCapture()
            guard settings == wanted, starting else {
                try? await stream.stopCapture()
                output.invalidate()
                return
            }
            self.stream = stream
            self.output = output
            displayID = display.displayID
            starting = false
            holdDisplayAwake(true)
            output.requestKeyframe()
            Log.info("Screen sharing started at \(width)x\(height), \(wanted.fps) fps", category: "remote")
        } catch {
            guard starting else { return }
            Log.warning("Screen capture failed to start: \(error.localizedDescription)", category: "remote")
            if !CGPreflightScreenCaptureAccess() {
                fail("screen_permission", "Notchy needs the Screen Recording permission. On the Mac: System Settings → Privacy & Security → Screen & System Audio Recording → Notchy.")
            } else {
                fail("screen_error", "Screen capture couldn't start: \(error.localizedDescription)")
            }
        }
    }

    private func fail(_ code: String, _ message: String) {
        tearDown()
        settings = nil
        server?.screenStopped(code: code, message: message)
    }

    private func tearDown() {
        starting = false
        if let stream {
            Task { try? await stream.stopCapture() }
        }
        stream = nil
        output?.invalidate()
        output = nil
        input.releaseButtons(displayBounds: CGDisplayBounds(displayID))
        holdDisplayAwake(false)
    }

    private static func even(_ value: Double) -> Int {
        max(2, Int(value) / 2 * 2)
    }

    // MARK: Display power

    /// Turns the display on if it was asleep, as a key press would.
    private func wakeDisplay() {
        var id: IOPMAssertionID = 0
        if IOPMAssertionDeclareUserActivity("Notchy screen sharing" as CFString, kIOPMUserActiveLocal, &id) == kIOReturnSuccess {
            IOPMAssertionRelease(id)
        }
    }

    /// Keeps the display from sleeping while someone watches it.
    private func holdDisplayAwake(_ on: Bool) {
        if on, displayAssertion == 0 {
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                        "Notchy screen sharing" as CFString, &displayAssertion)
        } else if !on, displayAssertion != 0 {
            IOPMAssertionRelease(displayAssertion)
            displayAssertion = 0
        }
    }
}

extension ScreenShare: SCStreamDelegate {
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        let message = error.localizedDescription
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard self.stream === stream else { return }
                Log.warning("Screen capture stopped: \(message)", category: "remote")
                self.fail("screen_error", "Screen capture stopped: \(message)")
            }
        }
    }
}

private extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

// MARK: - Capture output and encoder

/// Receives frames on its own queue and encodes them. Everything here runs on `queue`,
/// except the encoder's output handler, which only packs data and calls back.
nonisolated final class ScreenStreamOutput: NSObject, SCStreamOutput, @unchecked Sendable {
    let queue = DispatchQueue(label: "notchy.screen-share", qos: .userInteractive)
    var onParameterSets: (([Data]) -> Void)?
    var onFrame: ((Data, Bool, UInt64) -> Void)?

    private var session: VTCompressionSession?
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastParameterSets: [Data] = []
    private let lock = NSLock()
    private var keyframeWanted = true
    private var invalidated = false

    init?(width: Int, height: Int, fps: Int, bitrate: Int) {
        super.init()
        guard let session = Self.makeSession(width: width, height: height, fps: fps, bitrate: bitrate) else { return nil }
        self.session = session
    }

    private static func makeSession(width: Int, height: Int, fps: Int, bitrate: Int) -> VTCompressionSession? {
        func create(lowLatency: Bool) -> VTCompressionSession? {
            var spec: [CFString: Any] = [:]
            if lowLatency { spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
            var session: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: nil, width: Int32(width), height: Int32(height),
                codecType: kCMVideoCodecType_H264, encoderSpecification: spec as CFDictionary,
                imageBufferAttributes: nil, compressedDataAllocator: nil,
                outputCallback: nil, refcon: nil, compressionSessionOut: &session)
            return status == noErr ? session : nil
        }
        let lowLatency = create(lowLatency: true)
        guard let session = lowLatency ?? create(lowLatency: false) else { return nil }
        func set(_ key: CFString, _ value: Any) { VTSessionSetProperty(session, key: key, value: value as CFTypeRef) }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue as Any)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse as Any)
        if VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel,
                                value: kVTProfileLevel_H264_ConstrainedHigh_AutoLevel) != noErr {
            set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Main_AutoLevel)
        }
        set(kVTCompressionPropertyKey_ExpectedFrameRate, fps as NSNumber)
        set(kVTCompressionPropertyKey_AverageBitRate, (bitrate * 1000) as NSNumber)
        // Rarely needed with keyframes on request, but bounds how long a lost frame smears.
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 20 as NSNumber)
        VTCompressionSessionPrepareToEncodeFrames(session)
        return session
    }

    func setBitrate(_ kbps: Int) {
        queue.async {
            guard let session = self.session else { return }
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: (kbps * 1000) as NSNumber)
        }
    }

    /// The next frame is a keyframe. When the screen is still, the last frame is encoded
    /// again now, because ScreenCaptureKit sends nothing until something changes.
    func requestKeyframe() {
        lock.lock(); keyframeWanted = true; lock.unlock()
        queue.async {
            guard let buffer = self.lastPixelBuffer else { return }
            self.encode(buffer)
        }
    }

    func invalidate() {
        queue.async {
            self.invalidated = true
            if let session = self.session {
                VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
                VTCompressionSessionInvalidate(session)
            }
            self.session = nil
            self.lastPixelBuffer = nil
            self.onFrame = nil
            self.onParameterSets = nil
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !invalidated,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let pixelBuffer = sampleBuffer.imageBuffer else { return }
        lastPixelBuffer = pixelBuffer
        encode(pixelBuffer)
    }

    func encode(_ pixelBuffer: CVPixelBuffer) {
        guard let session, !invalidated else { return }
        lock.lock()
        let forceKeyframe = keyframeWanted
        keyframeWanted = false
        lock.unlock()
        let time = CMClockGetTime(CMClockGetHostTimeClock())
        let properties: CFDictionary? = forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil
        VTCompressionSessionEncodeFrame(session, imageBuffer: pixelBuffer, presentationTimeStamp: time,
                                        duration: .invalid, frameProperties: properties, infoFlagsOut: nil) { [weak self] status, _, sampleBuffer in
            guard let self, status == noErr, let sampleBuffer else {
                if status != noErr { self?.lock.lock(); self?.keyframeWanted = true; self?.lock.unlock() }
                return
            }
            self.deliver(sampleBuffer, time: time)
        }
    }

    private func deliver(_ sampleBuffer: CMSampleBuffer, time: CMTime) {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
        let keyframe = (attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) != true
        if keyframe, let format = CMSampleBufferGetFormatDescription(sampleBuffer) {
            let sets = Self.parameterSets(format)
            lock.lock()
            let changed = sets != lastParameterSets
            if changed { lastParameterSets = sets }
            lock.unlock()
            if changed { onParameterSets?(sets) }
        }
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        let length = CMBlockBufferGetDataLength(block)
        var data = Data(count: length)
        let status = data.withUnsafeMutableBytes { raw in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
        }
        guard status == kCMBlockBufferNoErr else { return }
        let micros = UInt64(max(0, CMTimeGetSeconds(time)) * 1_000_000)
        onFrame?(data, keyframe, micros)
    }

    private static func parameterSets(_ format: CMFormatDescription) -> [Data] {
        var count = 0
        var headerLength: Int32 = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: &count, nalUnitHeaderLengthOut: &headerLength) == noErr else { return [] }
        var sets: [Data] = []
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let pointer {
                sets.append(Data(bytes: pointer, count: size))
            }
        }
        return sets
    }
}

// MARK: - Indicator

/// A small floating bar on the Mac while its screen is shared: who is watching, and Stop.
final class ScreenShareIndicator {
    var onStop: (() -> Void)?
    private var panel: NSPanel?
    private var label: NSTextField?

    func update(viewers: [String]) {
        guard !viewers.isEmpty else {
            panel?.orderOut(nil)
            panel = nil
            return
        }
        if panel == nil { makePanel() }
        label?.stringValue = "Screen shared with \(viewers.joined(separator: ", "))"
        layout()
        panel?.orderFrontRegardless()
    }

    private func makePanel() {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 34),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false

        let background = NSVisualEffectView()
        background.material = .hudWindow
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 17
        background.appearance = NSAppearance(named: .darkAqua)

        let icon = NSImageView(image: NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = .systemPurple
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .white
        let stop = NSButton(title: "Stop", target: self, action: #selector(stopPressed))
        stop.bezelStyle = .rounded
        stop.controlSize = .small

        let row = NSStackView(views: [icon, label, stop])
        row.orientation = .horizontal
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 4, left: 12, bottom: 4, right: 6)
        row.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            row.topAnchor.constraint(equalTo: background.topAnchor),
            row.bottomAnchor.constraint(equalTo: background.bottomAnchor),
        ])
        panel.contentView = background
        self.panel = panel
        self.label = label
    }

    private func layout() {
        guard let panel, let content = panel.contentView, let screen = NSScreen.main else { return }
        content.layoutSubtreeIfNeeded()
        let size = NSSize(width: max(200, content.fittingSize.width), height: 34)
        let visible = screen.visibleFrame
        panel.setFrame(NSRect(x: visible.maxX - size.width - 12, y: visible.maxY - size.height - 10,
                              width: size.width, height: size.height), display: true)
    }

    @objc private func stopPressed() {
        onStop?()
    }
}
