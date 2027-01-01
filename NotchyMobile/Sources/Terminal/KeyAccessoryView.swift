import SwiftTerm
import UIKit

/// The row above the keyboard: Esc, Ctrl, Tab, Option, Ctrl-C, arrows (auto-repeat),
/// common symbols, paste and hide. Replaces SwiftTerm's `TerminalAccessory`, which has no
/// Ctrl-C, Option or paste key and whose internals can't be extended.
final class KeyAccessoryView: UIInputView {
    enum Arrow { case up, down, left, right }

    weak var terminalView: TerminalView? {
        didSet { observeModifiers() }
    }

    private let scrollView = UIScrollView()
    private let stack = UIStackView()
    private var controlButton: UIButton?
    private var optionButton: UIButton?
    private var repeatTimer: Timer?
    private var repeatStart: Timer?
    private var observers: [NSObjectProtocol] = []

    init(frame: CGRect) {
        super.init(frame: frame, inputViewStyle: .keyboard)
        allowsSelfSizing = true
        autoresizingMask = .flexibleWidth
        build()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: 44)
    }

    private func build() {
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.alwaysBounceHorizontal = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)

        stack.axis = .horizontal
        stack.spacing = 6
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stack)

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -6),
            stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 5),
            stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -5),
            stack.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor, constant: -10),
        ])

        add(title: "esc", label: "Escape") { [weak self] in self?.send([0x1b]) }
        controlButton = add(title: "ctrl", label: "Control", toggles: true) { [weak self] in
            guard let view = self?.terminalView else { return }
            view.controlModifier.toggle()
            self?.controlButton?.isSelected = view.controlModifier
        }
        add(symbol: "arrow.right.to.line", label: "Tab") { [weak self] in self?.send([0x09]) }
        optionButton = add(symbol: "option", label: "Option", toggles: true) { [weak self] in
            guard let view = self?.terminalView else { return }
            view.metaModifier.toggle()
            self?.optionButton?.isSelected = view.metaModifier
        }
        add(title: "^C", label: "Control C") { [weak self] in self?.send([0x03]) }
        addRepeating(symbol: "arrow.left", label: "Left") { [weak self] in self?.sendArrow(.left) }
        addRepeating(symbol: "arrow.up", label: "Up") { [weak self] in self?.sendArrow(.up) }
        addRepeating(symbol: "arrow.down", label: "Down") { [weak self] in self?.sendArrow(.down) }
        addRepeating(symbol: "arrow.right", label: "Right") { [weak self] in self?.sendArrow(.right) }
        for symbol in ["/", "~", "|", "-", "`"] {
            add(title: symbol, label: symbol) { [weak self] in self?.terminalView?.insertText(symbol) }
        }
        add(symbol: "doc.on.clipboard", label: "Paste") { [weak self] in self?.terminalView?.paste(nil) }
        add(symbol: "keyboard.chevron.compact.down", label: "Hide keyboard") { [weak self] in
            _ = self?.terminalView?.resignFirstResponder()
        }
    }

    // MARK: Keys

    private func send(_ bytes: [UInt8]) {
        UIDevice.current.playInputClick()
        terminalView?.send(bytes)
    }

    func sendArrow(_ arrow: Arrow) {
        guard let view = terminalView else { return }
        let app = view.getTerminal().applicationCursor
        switch arrow {
        case .up: view.send(app ? EscapeSequences.moveUpApp : EscapeSequences.moveUpNormal)
        case .down: view.send(app ? EscapeSequences.moveDownApp : EscapeSequences.moveDownNormal)
        case .left: view.send(app ? EscapeSequences.moveLeftApp : EscapeSequences.moveLeftNormal)
        case .right: view.send(app ? EscapeSequences.moveRightApp : EscapeSequences.moveRightNormal)
        }
    }

    /// SwiftTerm clears its modifiers after the next key; mirror that in the buttons.
    private func observeModifiers() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        guard let terminalView else { return }
        observers.append(NotificationCenter.default.addObserver(
            forName: .terminalViewControlModifierReset, object: terminalView, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.controlButton?.isSelected = false }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: .terminalViewMetaModifierReset, object: terminalView, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.optionButton?.isSelected = false }
        })
    }

    // MARK: Buttons

    @discardableResult
    private func add(title: String? = nil, symbol: String? = nil, label: String, toggles: Bool = false,
                     action: @escaping () -> Void) -> UIButton {
        let button = makeButton(title: title, symbol: symbol, label: label, toggles: toggles)
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        stack.addArrangedSubview(button)
        return button
    }

    /// Fires on touch down, then repeats after 0.5 s every 0.08 s until released.
    private func addRepeating(symbol: String, label: String, action: @escaping () -> Void) {
        let button = makeButton(title: nil, symbol: symbol, label: label, toggles: false)
        button.addAction(UIAction { [weak self] _ in
            UIDevice.current.playInputClick()
            action()
            self?.startRepeating(action)
        }, for: .touchDown)
        for event: UIControl.Event in [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit] {
            button.addAction(UIAction { [weak self] _ in self?.stopRepeating() }, for: event)
        }
        stack.addArrangedSubview(button)
    }

    private func startRepeating(_ action: @escaping () -> Void) {
        stopRepeating()
        repeatStart = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { _ in
                    MainActor.assumeIsolated { action() }
                }
            }
        }
    }

    private func stopRepeating() {
        repeatStart?.invalidate()
        repeatStart = nil
        repeatTimer?.invalidate()
        repeatTimer = nil
    }

    private func makeButton(title: String?, symbol: String?, label: String, toggles: Bool) -> UIButton {
        var config = UIButton.Configuration.filled()
        config.baseBackgroundColor = UIColor(white: 0.32, alpha: 1)
        config.baseForegroundColor = .white
        config.cornerStyle = .medium
        config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10)
        if let title {
            var attributed = AttributedString(title)
            attributed.font = .monospacedSystemFont(ofSize: 15, weight: .medium)
            config.attributedTitle = attributed
        }
        if let symbol {
            config.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .medium))
        }
        let button = UIButton(configuration: config)
        button.accessibilityLabel = label
        if toggles {
            button.configurationUpdateHandler = { button in
                var updated = button.configuration
                updated?.baseBackgroundColor = button.isSelected ? .systemBlue : UIColor(white: 0.32, alpha: 1)
                button.configuration = updated
            }
        }
        button.widthAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 32).isActive = true
        return button
    }
}

extension KeyAccessoryView: UIInputViewAudioFeedback {
    var enableInputClicksWhenVisible: Bool { true }
}
