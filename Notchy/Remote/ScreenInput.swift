import AppKit
import CoreGraphics

/// Posts a remote viewer's pointer and keyboard actions as system events (needs the
/// Accessibility permission). Coordinates arrive as fractions of the shared display.
final class ScreenInput {
    private let source = CGEventSource(stateID: .hidSystemState)
    /// The button held by a `down` without its `up` yet, so moves become drags.
    private var heldButton: CGMouseButton?
    private var location = CGPoint.zero

    func post(_ input: RemoteScreenInput, displayBounds: CGRect) {
        if let x = input.x, let y = input.y {
            location = CGPoint(x: displayBounds.minX + min(max(x, 0), 1) * displayBounds.width,
                               y: displayBounds.minY + min(max(y, 0), 1) * displayBounds.height)
        }
        let button: CGMouseButton = input.button == "right" ? .right : .left
        let flags = Self.flags(input.modifiers)
        switch input.kind {
        case "move":
            mouse(heldButton.map { $0 == .right ? .rightMouseDragged : .leftMouseDragged } ?? .mouseMoved,
                  button: heldButton ?? .left, clicks: 0, flags: flags)
        case "down":
            heldButton = button
            mouse(button == .right ? .rightMouseDown : .leftMouseDown, button: button, clicks: input.clickCount ?? 1, flags: flags)
        case "up":
            mouse(button == .right ? .rightMouseUp : .leftMouseUp, button: button, clicks: input.clickCount ?? 1, flags: flags)
            heldButton = nil
        case "click":
            let clicks = min(max(input.clickCount ?? 1, 1), 3)
            mouse(.mouseMoved, button: .left, clicks: 0, flags: [])
            mouse(button == .right ? .rightMouseDown : .leftMouseDown, button: button, clicks: clicks, flags: flags)
            mouse(button == .right ? .rightMouseUp : .leftMouseUp, button: button, clicks: clicks, flags: flags)
        case "scroll":
            if input.x != nil { mouse(.mouseMoved, button: .left, clicks: 0, flags: []) }
            // Content follows the finger: moving it down by dy points shows what is above.
            let dy = Int32(clamping: Int((input.dy ?? 0).rounded()))
            let dx = Int32(clamping: Int((input.dx ?? 0).rounded()))
            if let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) {
                event.location = location
                event.post(tap: .cghidEventTap)
            }
        case "key":
            guard let key = input.key else { return }
            pressKey(key, flags: flags)
        case "text":
            guard let text = input.text else { return }
            type(text)
        default:
            break
        }
    }

    /// Lets go of a button a viewer left held (it disconnected mid-drag).
    func releaseButtons(displayBounds: CGRect) {
        guard let button = heldButton else { return }
        mouse(button == .right ? .rightMouseUp : .leftMouseUp, button: button, clicks: 1, flags: [])
        heldButton = nil
    }

    private func mouse(_ type: CGEventType, button: CGMouseButton, clicks: Int, flags: CGEventFlags) {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: location, mouseButton: button) else { return }
        if clicks > 0 { event.setIntegerValueField(.mouseEventClickState, value: Int64(clicks)) }
        if !flags.isEmpty { event.flags = flags }
        event.post(tap: .cghidEventTap)
    }

    private func pressKey(_ key: String, flags: CGEventFlags) {
        if let code = Self.namedKeys[key] {
            keyEvent(code, flags: flags)
            return
        }
        guard key.count == 1, let character = key.first else { return }
        // A shortcut needs the real key (Cmd+C): find it on a US layout.
        if !flags.isEmpty, let code = Self.usKeys[Character(character.lowercased())] {
            var all = flags
            if character.isUppercase { all.insert(.maskShift) }
            keyEvent(code, flags: all)
            return
        }
        type(String(character), flags: flags)
    }

    private func keyEvent(_ code: CGKeyCode, flags: CGEventFlags) {
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { continue }
            event.flags = flags
            event.post(tap: .cghidEventTap)
        }
    }

    /// Types text whatever the keyboard layout, in chunks the event can carry.
    private func type(_ text: String, flags: CGEventFlags = []) {
        var chunk: [UniChar] = []
        func flush() {
            guard !chunk.isEmpty else { return }
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                event.flags = flags
                event.post(tap: .cghidEventTap)
            }
            chunk.removeAll()
        }
        for character in text {
            if character == "\n" || character == "\r" {
                flush()
                keyEvent(36, flags: flags)
                continue
            }
            let units = Array(String(character).utf16)
            if chunk.count + units.count > 16 { flush() }
            chunk.append(contentsOf: units)
        }
        flush()
    }

    private static func flags(_ names: [String]?) -> CGEventFlags {
        var flags: CGEventFlags = []
        for name in names ?? [] {
            switch name {
            case "command": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "option": flags.insert(.maskAlternate)
            case "control": flags.insert(.maskControl)
            default: break
            }
        }
        return flags
    }

    private static let namedKeys: [String: CGKeyCode] = [
        "return": 36, "tab": 48, "space": 49, "delete": 51, "escape": 53, "forwardDelete": 117,
        "home": 115, "end": 119, "pageUp": 116, "pageDown": 121,
        "left": 123, "right": 124, "down": 125, "up": 126,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
        "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
    ]

    /// ANSI key codes for a US layout, for shortcuts.
    private static let usKeys: [Character: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
        "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
        "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38,
        "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47,
        "`": 50, " ": 49,
    ]
}
