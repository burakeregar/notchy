import AVFoundation
import SwiftUI
import UIKit

/// The Mac's screen, zoomable, with touch mapped to the mouse:
/// - tap: click there (a second tap soon after at the same spot: double-click)
/// - two-finger tap: right-click
/// - touch and hold, then move: drag (press, move, release)
/// - two-finger drag: scroll; pinch: zoom; one-finger drag while zoomed: move around
struct ScreenCanvas: UIViewRepresentable {
    var session: ScreenSession
    @Binding var keyboardShown: Bool

    func makeUIView(context: Context) -> ScreenCanvasView {
        let view = ScreenCanvasView(session: session)
        view.onKeyboardHidden = { keyboardShown = false }
        return view
    }

    func updateUIView(_ view: ScreenCanvasView, context: Context) {
        view.updateAspect(session.info)
        view.setKeyboard(shown: keyboardShown)
        view.refreshKeyBar()
    }
}

final class ScreenCanvasView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    private let session: ScreenSession
    private let scrollView = UIScrollView()
    private let videoView = VideoView()
    private let keyCatcher: KeyCatcherView
    private var aspect: CGSize = CGSize(width: 16, height: 10)
    private var pointSize: CGSize = CGSize(width: 1440, height: 900)
    var onKeyboardHidden: (() -> Void)?

    private var lastTap: (time: Date, point: CGPoint)?
    private var tapCount = 1
    private var pinch: UIPinchGestureRecognizer? { scrollView.pinchGestureRecognizer }
    /// A two-finger gesture turns into either a scroll or a zoom, whichever shows first.
    private enum TwoFingerMode { case undecided, scroll, zoom }
    private var twoFingerMode = TwoFingerMode.undecided
    private var scrollStart: CGPoint = .zero

    init(session: ScreenSession) {
        self.session = session
        keyCatcher = KeyCatcherView(session: session)
        super.init(frame: .zero)
        backgroundColor = .black

        scrollView.delegate = self
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 6
        scrollView.bouncesZoom = true
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.panGestureRecognizer.maximumNumberOfTouches = 1
        scrollView.delaysContentTouches = false
        addSubview(scrollView)
        scrollView.addSubview(videoView)
        addSubview(keyCatcher)

        session.display = { [weak self] sample in self?.videoView.enqueue(sample) ?? false }
        session.flushDisplay = { [weak self] in self?.videoView.flush() }

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        videoView.addGestureRecognizer(tap)

        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(twoFingerTapped(_:)))
        twoFingerTap.numberOfTouchesRequired = 2
        videoView.addGestureRecognizer(twoFingerTap)

        let hold = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
        hold.minimumPressDuration = 0.35
        hold.allowableMovement = 12
        videoView.addGestureRecognizer(hold)
        tap.require(toFail: hold)

        let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
        scroll.minimumNumberOfTouches = 2
        scroll.maximumNumberOfTouches = 2
        scroll.delegate = self
        videoView.addGestureRecognizer(scroll)
        pinch?.addTarget(self, action: #selector(pinched(_:)))
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: Layout

    func updateAspect(_ info: RemoteScreenInfo?) {
        guard let info else { return }
        let newAspect = CGSize(width: info.width, height: info.height)
        pointSize = CGSize(width: info.pointWidth, height: info.pointHeight)
        guard newAspect != aspect else { return }
        aspect = newAspect
        scrollView.zoomScale = 1
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = self.bounds
        // A new size (rotation, keyboard): start again from the whole screen in view.
        if scrollView.frame.size != bounds.size { scrollView.zoomScale = 1 }
        scrollView.frame = bounds
        if scrollView.zoomScale == 1 {
            videoView.frame = CGRect(origin: .zero, size: AVMakeRect(aspectRatio: aspect, insideRect: bounds).size)
            scrollView.contentSize = videoView.frame.size
        }
        centerContent()
    }

    private func centerContent() {
        let size = videoView.frame.size
        let x = max(0, (scrollView.bounds.width - size.width) / 2)
        let y = max(0, (scrollView.bounds.height - size.height) / 2)
        scrollView.contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { videoView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) { centerContent() }

    // MARK: Gestures

    /// The point in the picture as fractions of its size.
    private func fraction(_ recognizer: UIGestureRecognizer) -> CGPoint {
        let point = recognizer.location(in: videoView)
        let size = videoView.bounds.size
        guard size.width > 0, size.height > 0 else { return .zero }
        return CGPoint(x: min(max(point.x / size.width, 0), 1), y: min(max(point.y / size.height, 0), 1))
    }

    @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
        let point = fraction(recognizer)
        let screenPoint = recognizer.location(in: self)
        let now = Date()
        if let last = lastTap, now.timeIntervalSince(last.time) < 0.4,
           hypot(screenPoint.x - last.point.x, screenPoint.y - last.point.y) < 24 {
            tapCount = min(tapCount + 1, 3)
        } else {
            tapCount = 1
        }
        lastTap = (now, screenPoint)
        session.click(at: point, count: tapCount)
    }

    @objc private func twoFingerTapped(_ recognizer: UITapGestureRecognizer) {
        session.click(at: fraction(recognizer), right: true)
    }

    @objc private func held(_ recognizer: UILongPressGestureRecognizer) {
        let point = fraction(recognizer)
        switch recognizer.state {
        case .began:
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            session.press(true, at: point)
        case .changed:
            session.move(to: point)
        case .ended, .cancelled, .failed:
            session.press(false, at: point)
        default:
            break
        }
    }

    @objc private func scrolled(_ recognizer: UIPanGestureRecognizer) {
        switch recognizer.state {
        case .began:
            twoFingerMode = .undecided
            scrollStart = .zero
        case .changed:
            let translation = recognizer.translation(in: videoView)
            if twoFingerMode == .undecided, hypot(translation.x, translation.y) * scrollView.zoomScale > 14 {
                twoFingerMode = .scroll
                // Cancel the zoom that may have started with the same fingers.
                pinch?.isEnabled = false
                pinch?.isEnabled = true
            }
            guard twoFingerMode == .scroll else { return }
            let delta = CGPoint(x: translation.x - scrollStart.x, y: translation.y - scrollStart.y)
            scrollStart = translation
            let scale = videoView.bounds.width > 0 ? pointSize.width / videoView.bounds.width : 1
            session.scroll(at: fraction(recognizer), dx: delta.x * scale, dy: delta.y * scale)
        default:
            twoFingerMode = .undecided
        }
    }

    @objc private func pinched(_ recognizer: UIPinchGestureRecognizer) {
        if recognizer.state == .changed, twoFingerMode == .undecided, abs(recognizer.scale - 1) > 0.08 {
            twoFingerMode = .zoom
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        other === pinch
    }

    // MARK: Keyboard

    func setKeyboard(shown: Bool) {
        if shown, !keyCatcher.isFirstResponder {
            keyCatcher.onResign = { [weak self] in self?.onKeyboardHidden?() }
            keyCatcher.becomeFirstResponder()
        } else if !shown, keyCatcher.isFirstResponder {
            keyCatcher.resignFirstResponder()
        }
    }

    func refreshKeyBar() {
        keyCatcher.refreshKeyBar()
    }
}

/// A view whose layer shows decoded video.
final class VideoView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    private var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        displayLayer.videoGravity = .resize
        backgroundColor = .black
        isUserInteractionEnabled = true
    }

    required init?(coder: NSCoder) { fatalError() }

    /// False when the decoder failed and needs a keyframe.
    func enqueue(_ sample: CMSampleBuffer) -> Bool {
        let renderer = displayLayer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
            return false
        }
        renderer.enqueue(sample)
        return true
    }

    func flush() {
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: false, completionHandler: nil)
    }
}

/// Takes keyboard input for the Mac, with a key bar above the keyboard for the keys an
/// iPhone keyboard lacks (Esc, Tab, arrows, modifiers).
final class KeyCatcherView: UIView, UIKeyInput {
    private let session: ScreenSession
    var onResign: (() -> Void)?
    private lazy var keyBar = ScreenKeyBar(session: session) { [weak self] in
        self?.resignFirstResponder()
    }

    // UITextInputTraits: send exactly what is typed.
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var keyboardAppearance: UIKeyboardAppearance = .dark
    var inlinePredictionType: UITextInlinePredictionType = .no

    init(session: ScreenSession) {
        self.session = session
        super.init(frame: .zero)
        isHidden = false
        alpha = 0.01
    }

    required init?(coder: NSCoder) { fatalError() }

    override var canBecomeFirstResponder: Bool { true }
    override var inputAccessoryView: UIView? { keyBar }

    @discardableResult
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { onResign?() }
        return resigned
    }

    var hasText: Bool { true }

    func insertText(_ text: String) {
        session.type(text)
        keyBar.refresh()
    }

    func deleteBackward() {
        session.key("delete")
        keyBar.refresh()
    }

    func refreshKeyBar() { keyBar.refresh() }
}

/// The row of extra keys above the keyboard.
final class ScreenKeyBar: UIInputView {
    private let session: ScreenSession
    private let onHide: () -> Void
    private var modifierButtons: [String: UIButton] = [:]

    init(session: ScreenSession, onHide: @escaping () -> Void) {
        self.session = session
        self.onHide = onHide
        super.init(frame: CGRect(x: 0, y: 0, width: 0, height: 46), inputViewStyle: .keyboard)
        allowsSelfSizing = true

        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        let row = UIStackView()
        row.axis = .horizontal
        row.spacing = 6
        row.alignment = .center

        row.addArrangedSubview(button("esc") { session.key("escape") })
        row.addArrangedSubview(button("tab") { session.key("tab") })
        for (name, symbol) in [("command", "⌘"), ("option", "⌥"), ("control", "⌃"), ("shift", "⇧")] {
            let b = button(symbol) { [weak self] in
                session.toggleModifier(name)
                self?.refresh()
            }
            modifierButtons[name] = b
            row.addArrangedSubview(b)
        }
        for (name, symbol) in [("left", "←"), ("up", "↑"), ("down", "↓"), ("right", "→")] {
            row.addArrangedSubview(button(symbol) { session.key(name) })
        }
        row.addArrangedSubview(button("⌦") { session.key("forwardDelete") })
        row.addArrangedSubview(button("⌘C") { session.key("c", modifiers: ["command"]) })
        row.addArrangedSubview(button("⌘V") { session.key("v", modifiers: ["command"]) })
        row.addArrangedSubview(button("⌘Z") { session.key("z", modifiers: ["command"]) })
        let hide = button("") { [weak self] in self?.onHide() }
        hide.setImage(UIImage(systemName: "keyboard.chevron.compact.down"), for: .normal)
        row.addArrangedSubview(hide)

        scroll.translatesAutoresizingMaskIntoConstraints = false
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        scroll.addSubview(row)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(equalToConstant: 46),
            row.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -8),
            row.centerYAnchor.constraint(equalTo: scroll.frameLayoutGuide.centerYAnchor),
            row.heightAnchor.constraint(equalToConstant: 36),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    private func button(_ title: String, action: @escaping () -> Void) -> UIButton {
        var configuration = UIButton.Configuration.gray()
        configuration.title = title
        configuration.cornerStyle = .medium
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 11, bottom: 6, trailing: 11)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.monospacedSystemFont(ofSize: 15, weight: .medium)
            return attributes
        }
        let button = UIButton(configuration: configuration, primaryAction: UIAction { _ in
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        })
        return button
    }

    func refresh() {
        for (name, button) in modifierButtons {
            let on = session.stickyModifiers.contains(name)
            var configuration = on ? UIButton.Configuration.filled() : UIButton.Configuration.gray()
            configuration.title = button.configuration?.title
            configuration.cornerStyle = .medium
            configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 11, bottom: 6, trailing: 11)
            configuration.titleTextAttributesTransformer = button.configuration?.titleTextAttributesTransformer
            button.configuration = configuration
        }
    }
}
