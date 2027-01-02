import SwiftUI
import UIKit

/// Unlock Mac: macOS Screen Sharing, straight to the Mac over Tailscale. Works when Notchy
/// doesn't, and its keyboard works on the lock screen.
struct ScreenSharingView: View {
    var macId: UUID

    private var store = PairingStore.shared
    private var manager = ConnectionManager.shared

    init(macId: UUID) {
        self.macId = macId
    }

    var body: some View {
        if let pairing = store.pairing(macId) {
            ScreenSharingContent(session: ScreenSharingStore.shared.session(
                for: pairing, suggestedUsername: manager.connection(macId)?.mac?.accountName))
        } else {
            ContentUnavailableView("Mac Not Found", systemImage: "laptopcomputer.slash")
        }
    }
}

private struct ScreenSharingContent: View {
    @State var session: ScreenSharingSession
    @State private var keyboardShown = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black.ignoresSafeArea()
                VNCCanvas(session: session, keyboardShown: $keyboardShown)
                    .ignoresSafeArea(.container, edges: .horizontal)
                    .opacity(session.hasPicture ? 1 : 0)
                overlay
            }
            if session.phase == .connected && !keyboardShown {
                unlockBar
            }
        }
        .navigationTitle("Unlock \(session.pairing.macName)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if keyboardShown {
                    Button("Hide Keyboard", systemImage: "keyboard.chevron.compact.down") { keyboardShown = false }
                }
                Menu {
                    Button("Use Another Account", systemImage: "person.crop.circle") { session.changeAccount() }
                    if session.hasSavedPassword {
                        Button("Forget Saved Password", systemImage: "key.slash", role: .destructive) { session.forgetPassword() }
                    }
                } label: {
                    Label("Options", systemImage: "ellipsis")
                }
            }
        }
        .onAppear {
            ScreenSharingStore.shared.retain(session.pairing.id)
            session.setVisible(true)
            session.start()
        }
        .onDisappear {
            // Kept (paused) while the Mac's screen view is showing: disconnecting would lock
            // the Mac again. The store disconnects once neither screen is showing.
            session.setVisible(false)
            ScreenSharingStore.shared.release(session.pairing.id)
        }
        .onChange(of: scenePhase) { _, phase in
            // Going to the background disconnects (the store sees to it).
            if phase == .active { session.start() }
        }
    }

    // MARK: States

    @ViewBuilder private var overlay: some View {
        switch session.phase {
        case .signIn:
            SignInForm(session: session)
        case .connecting(let text):
            ProgressView(text)
                .tint(.white)
                .foregroundStyle(.white)
        case .failed(let message):
            ContentUnavailableView {
                Label("Couldn't Connect", systemImage: "display.trianglebadge.exclamationmark")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") { session.start() }
                    .buttonStyle(.borderedProminent)
                Button("Use Another Account") { session.changeAccount() }
            }
        case .connected:
            VStack {
                if !session.hasPicture {
                    Spacer()
                    ProgressView("Waiting for the picture…").tint(.white).foregroundStyle(.white)
                }
                Spacer()
                if let notice = session.notice {
                    Label(notice, systemImage: "info.circle")
                        .font(.footnote)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                        .padding(12)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private var unlockBar: some View {
        VStack(spacing: 10) {
            Button {
                Task { await session.enterPassword() }
            } label: {
                HStack(spacing: 8) {
                    if session.typingPassword {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: "lock.open.fill")
                    }
                    Text(session.typingPassword ? "Typing…" : "Enter Password")
                }
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 50)
            }
            .buttonStyle(.borderedProminent)
            .disabled(session.typingPassword)

            HStack {
                Button("Keyboard", systemImage: "keyboard") { keyboardShown = true }
                Spacer()
                Text("Tap to click · pinch to zoom")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .font(.subheadline)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 6)
        .background(.bar)
    }
}

// MARK: - Sign-in

private struct SignInForm: View {
    @Bindable var session: ScreenSharingSession
    @FocusState private var focus: Field?

    enum Field { case user, password }

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Image(systemName: "lock.open.display")
                        .font(.system(size: 34))
                        .foregroundStyle(.tint)
                    Text("Unlock \(session.pairing.macName)")
                        .font(.title3.weight(.semibold))
                    Text("Connects to macOS Screen Sharing through Tailscale. Its keyboard works on the lock screen, and it doesn't need Notchy to be running.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }
            if let notice = session.notice {
                Section {
                    Label(notice, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
            }
            Section {
                TextField("Account name", text: $session.username)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focus, equals: .user)
                    .submitLabel(.next)
                    .onSubmit { focus = .password }
                SecureField("Password", text: $session.password)
                    .textContentType(.password)
                    .focused($focus, equals: .password)
                    .submitLabel(.go)
                    .onSubmit { session.signIn() }
            } header: {
                Text("Mac account")
            } footer: {
                Text("The name and password you log in to the Mac with. They go only to the Mac, inside Tailscale.")
            }
            Section {
                Toggle("Remember Password", isOn: $session.remember)
            } footer: {
                Text("Kept in this iPhone's Keychain, never synced. Face ID is asked before it's typed on the Mac.")
            }
            Section {
                Button {
                    focus = nil
                    session.signIn()
                } label: {
                    Text("Connect")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                }
                .disabled(session.username.trimmingCharacters(in: .whitespaces).isEmpty || session.password.isEmpty)
            } footer: {
                Text("Screen Sharing has to be on: on the Mac, System Settings → General → Sharing → Screen Sharing. Notchy's Remote settings show whether it is.")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color(.systemGroupedBackground))
        .onAppear { focus = session.username.isEmpty ? .user : .password }
    }
}

// MARK: - Canvas

private struct VNCCanvas: UIViewRepresentable {
    var session: ScreenSharingSession
    @Binding var keyboardShown: Bool

    func makeUIView(context: Context) -> VNCCanvasView {
        let view = VNCCanvasView(session: session)
        view.onKeyboardHidden = { keyboardShown = false }
        return view
    }

    func updateUIView(_ view: VNCCanvasView, context: Context) {
        view.setKeyboard(shown: keyboardShown)
    }
}

private final class VNCCanvasView: UIView, UIScrollViewDelegate {
    private let session: ScreenSharingSession
    private let scrollView = UIScrollView()
    private let imageView = UIImageView()
    private let keyInput: VNCKeyInput
    private var imageSize = CGSize.zero
    var onKeyboardHidden: (() -> Void)?

    init(session: ScreenSharingSession) {
        self.session = session
        keyInput = VNCKeyInput(session: session)
        super.init(frame: .zero)
        backgroundColor = .black
        scrollView.delegate = self
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 6
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        addSubview(scrollView)
        imageView.isUserInteractionEnabled = true
        imageView.layer.magnificationFilter = .trilinear
        scrollView.addSubview(imageView)
        addSubview(keyInput)
        keyInput.onResign = { [weak self] in self?.onKeyboardHidden?() }

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        imageView.addGestureRecognizer(tap)
        let twoFinger = UITapGestureRecognizer(target: self, action: #selector(rightTapped(_:)))
        twoFinger.numberOfTouchesRequired = 2
        imageView.addGestureRecognizer(twoFinger)

        session.display = { [weak self] image in self?.show(image) }
    }

    required init?(coder: NSCoder) { fatalError() }

    private func show(_ image: CGImage) {
        imageView.image = UIImage(cgImage: image)
        let size = CGSize(width: image.width, height: image.height)
        if size != imageSize {
            imageSize = size
            scrollView.zoomScale = 1
            setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        scrollView.frame = bounds
        guard imageSize.width > 0, bounds.width > 0, scrollView.zoomScale == 1 else { centerContent(); return }
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let fitted = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        imageView.frame = CGRect(origin: .zero, size: fitted)
        scrollView.contentSize = fitted
        centerContent()
    }

    private func centerContent() {
        let content = scrollView.contentSize
        scrollView.contentInset = UIEdgeInsets(
            top: max(0, (bounds.height - content.height) / 2), left: max(0, (bounds.width - content.width) / 2),
            bottom: 0, right: 0)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { centerContent() }

    private func pixel(_ recognizer: UIGestureRecognizer) -> CGPoint {
        let point = recognizer.location(in: imageView)
        let bounds = imageView.bounds
        guard bounds.width > 0, bounds.height > 0 else { return .zero }
        return CGPoint(x: point.x / bounds.width * imageSize.width, y: point.y / bounds.height * imageSize.height)
    }

    @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
        session.click(atPixel: pixel(recognizer))
    }

    @objc private func rightTapped(_ recognizer: UITapGestureRecognizer) {
        session.click(atPixel: pixel(recognizer), right: true)
    }

    func setKeyboard(shown: Bool) {
        if shown, !keyInput.isFirstResponder {
            keyInput.becomeFirstResponder()
        } else if !shown, keyInput.isFirstResponder {
            _ = keyInput.resignFirstResponder()
        }
    }
}

/// The iPhone keyboard, typing on the Mac through Screen Sharing.
private final class VNCKeyInput: UIView, UIKeyInput {
    private let session: ScreenSharingSession
    var onResign: (() -> Void)?

    init(session: ScreenSharingSession) {
        self.session = session
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var canBecomeFirstResponder: Bool { true }
    var hasText: Bool { true }
    var autocorrectionType: UITextAutocorrectionType { get { .no } set {} }
    var autocapitalizationType: UITextAutocapitalizationType { get { .none } set {} }
    var smartQuotesType: UITextSmartQuotesType { get { .no } set {} }
    var smartDashesType: UITextSmartDashesType { get { .no } set {} }
    var spellCheckingType: UITextSpellCheckingType { get { .no } set {} }

    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        if result { onResign?() }
        return result
    }

    func insertText(_ text: String) {
        session.type(text)
    }

    func deleteBackward() {
        session.key(VNCKeysym.backspace)
    }

    override var inputAccessoryView: UIView? { accessory }

    private lazy var accessory: UIView = {
        let bar = UIStackView()
        bar.axis = .horizontal
        bar.distribution = .fillEqually
        bar.spacing = 6
        bar.frame = CGRect(x: 0, y: 0, width: 320, height: 44)
        bar.layoutMargins = UIEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        bar.isLayoutMarginsRelativeArrangement = true
        bar.backgroundColor = .secondarySystemBackground
        for (title, keysym) in [("esc", VNCKeysym.escape), ("tab", VNCKeysym.tab), ("←", VNCKeysym.left),
                                ("↑", VNCKeysym.up), ("↓", VNCKeysym.down), ("→", VNCKeysym.right), ("return", VNCKeysym.returnKey)] {
            var configuration = UIButton.Configuration.gray()
            configuration.title = title
            configuration.buttonSize = .small
            let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in self?.session.key(keysym) })
            bar.addArrangedSubview(button)
        }
        return bar
    }()
}
