import AppKit
import SwiftTerm

/// Makes the prompt in a terminal behave like a text field: click to place the cursor,
/// select with the mouse or Cmd+A, then delete or replace what is selected.
///
/// The text belongs to the program in the terminal, which only understands keys. So this
/// finds the prompt on screen, works out which keys get the cursor to a place, sends them,
/// and checks where the cursor really went before going on. It handles two prompts, Claude
/// Code's input box and the shell's command line, and leaves every other program alone.
///
/// (Claude Code has mouse support of its own, but only in its fullscreen mode, where
/// Notchy's scrollback, selection and copying don't work.)
final class PromptEditor {
    private unowned let view: ClickThroughTerminalView
    /// True while keys are being sent for an edit. Keys typed meanwhile wait in `heldEvents`,
    /// so they end up after the edit instead of in the middle of it.
    private(set) var isBusy = false
    private var heldEvents: [NSEvent] = []
    /// A triple click comes while its first click is still moving the cursor.
    private var selectsAllNext = false

    init(view: ClickThroughTerminalView) {
        self.view = view
    }

    // MARK: - Finding the prompt

    /// A caret position on screen: the cell the caret is in front of.
    private struct Spot: Equatable, Comparable {
        var row: Int
        var col: Int
        static func < (a: Spot, b: Spot) -> Bool { (a.row, a.col) < (b.row, b.col) }
    }

    private struct Prompt {
        enum Kind { case claude, shell }
        let kind: Kind
        /// Screen rows the text occupies.
        let rows: ClosedRange<Int>
        /// Column where text starts in every row. In a shell the first row also holds the
        /// shell's prompt; where that ends is only known by asking (see `shellTextStart`).
        let left: Int
    }

    private var terminal: Terminal { view.getTerminal() }

    private var cursor: Spot {
        let location = terminal.getCursorLocation()
        return Spot(row: location.y, col: location.x)
    }

    private func currentPrompt() -> Prompt? {
        // A program that asked for the mouse handles it itself.
        guard view.isFollowingOutput, terminal.mouseMode == .off,
              let process = view.process, process.running else { return nil }
        return tcgetpgrp(process.childfd) == process.shellPid ? shellPrompt() : claudePrompt()
    }

    /// Claude Code draws its input between two horizontal rules, after a two-column marker.
    private func claudePrompt() -> Prompt? {
        let row = cursor.row
        guard let top = (0..<row).reversed().first(where: isRule),
              let bottom = (row..<terminal.rows).first(where: isRule),
              top + 1 < bottom, cursor.col >= 2,
              let marker = terminal.getCharacter(col: 0, row: top + 1), marker != " ", marker != "\0"
        else { return nil }
        return Prompt(kind: .claude, rows: (top + 1)...(bottom - 1), left: 2)
    }

    private func isRule(_ row: Int) -> Bool {
        (0..<min(8, terminal.cols)).allSatisfy { terminal.getCharacter(col: $0, row: row) == "─" }
    }

    /// The command line the cursor is in, over as many rows as it wraps to.
    private func shellPrompt() -> Prompt? {
        var first = cursor.row
        while first > 0, terminal.getLine(row: first)?.isWrappedRow == true { first -= 1 }
        var last = cursor.row
        while last + 1 < terminal.rows, terminal.getLine(row: last + 1)?.isWrappedRow == true { last += 1 }
        return Prompt(kind: .shell, rows: first...last, left: 0)
    }

    /// Where the text in a row ends. Dim text is a placeholder or suggestion, not input.
    private func textEnd(row: Int, in prompt: Prompt) -> Int {
        var end = prompt.left
        for col in prompt.left..<terminal.cols {
            guard let cell = terminal.getCharData(col: col, row: row) else { break }
            let character = terminal.getCharacter(col: col, row: row) ?? " "
            if character != " ", character != "\0", !cell.attribute.style.contains(.dim) {
                end = col + max(1, Int(cell.width))
            }
        }
        // Trailing spaces can't be told from empty cells, but the cursor can be behind some.
        return row == cursor.row ? max(end, cursor.col) : end
    }

    private func textRange(of prompt: Prompt) -> (start: Spot, end: Spot) {
        var last = prompt.rows.upperBound
        while last > prompt.rows.lowerBound, last > cursor.row, textEnd(row: last, in: prompt) == prompt.left { last -= 1 }
        return (Spot(row: prompt.rows.lowerBound, col: prompt.left), Spot(row: last, col: textEnd(row: last, in: prompt)))
    }

    private func clamp(_ spot: Spot, to prompt: Prompt) -> Spot {
        let range = textRange(of: prompt)
        let row = min(max(spot.row, range.start.row), range.end.row)
        return Spot(row: row, col: min(max(spot.col, prompt.left), textEnd(row: row, in: prompt)))
    }

    // MARK: - Placeholders

    /// Claude Code shows long pastes and images as `[Pasted text #1 +29 lines]` or `[Image #2]`.
    /// To its editor each is a single character: one arrow key crosses it, one Backspace deletes it.
    private static let placeholder = #/\[[^\[\]]*#\d+[^\[\]]*\]/#

    private func placeholders(in prompt: Prompt) -> [(start: Spot, end: Spot)] {
        guard prompt.kind == .claude else { return [] }
        // All text as one string, since a placeholder can be wrapped, with where each character is.
        var text: [Character] = []
        var spots: [Spot] = []
        for row in prompt.rows {
            var col = prompt.left
            let end = textEnd(row: row, in: prompt)
            while col < end {
                let character = terminal.getCharacter(col: col, row: row) ?? " "
                text.append(character == "\0" ? " " : character)
                spots.append(Spot(row: row, col: col))
                col += max(1, Int(terminal.getCharData(col: col, row: row)?.width ?? 1))
            }
            text.append(" ")
            spots.append(Spot(row: row, col: end))
        }
        let string = String(text)
        guard string.count == spots.count else { return [] }
        return string.matches(of: Self.placeholder).map { match in
            let first = string.distance(from: string.startIndex, to: match.range.lowerBound)
            let length = string.distance(from: match.range.lowerBound, to: match.range.upperBound)
            let last = spots[first + length - 1]
            return (spots[first], Spot(row: last.row, col: last.col + 1))
        }
    }

    // MARK: - Moving the cursor

    /// How many presses of → lead from `a` to `b` (negative: ←), not counting what may lie
    /// between two rows: a line break or a space (one press), or nothing if a long word was
    /// split. The screen doesn't show which. So this can be too low but never too high, which
    /// matters at the ends of the text: presses beyond them do nothing and would be counted.
    private func steps(from a: Spot, to b: Spot, in prompt: Prompt) -> Int {
        guard a <= b else { return -steps(from: b, to: a, in: prompt) }
        if let item = placeholders(in: prompt).first(where: { a <= $0.start && $0.end <= b }) {
            return steps(from: a, to: item.start, in: prompt) + 1 + steps(from: item.end, to: b, in: prompt)
        }
        var count = 0
        for row in a.row...b.row {
            let start = row == a.row ? a.col : prompt.left
            let end = row == b.row ? b.col : textEnd(row: row, in: prompt)
            var col = start
            while col < end {
                col += max(1, Int(terminal.getCharData(col: col, row: row)?.width ?? 1))
                count += 1
            }
        }
        return count
    }

    /// Moves the cursor to `target`, given relative to the prompt's first row because output
    /// above can push the prompt down meanwhile. Returns the steps it took, nil if it
    /// couldn't get there.
    private func move(to target: Spot) async -> Int? {
        var total = 0
        var nudgedFrom: Spot?
        for _ in 0..<60 {
            guard let prompt = currentPrompt() else { return nil }
            let goal = Spot(row: target.row + prompt.rows.lowerBound, col: target.col)
            let start = cursor
            if start == goal { return total }
            var count = steps(from: start, to: goal, in: prompt)
            if count == 0 {
                // Only a row boundary is left. If crossing it led back here, there is nothing
                // at it and both sides are the same place.
                if nudgedFrom == start { return total }
                nudgedFrom = start
                count = start < goal ? 1 : -1
            }
            view.send(txt: String(repeating: count > 0 ? "\u{1b}[C" : "\u{1b}[D", count: abs(count)))
            guard await cursorMoved(from: start, of: prompt) else { return nil }
            total += count
        }
        return nil
    }

    /// Waits for the program to react and its cursor to come to rest. False if it never moved.
    private func cursorMoved(from start: Spot, of prompt: Prompt, timeout: TimeInterval = 0.5) async -> Bool {
        let before = Spot(row: start.row - prompt.rows.lowerBound, col: start.col)
        let deadline = Date().addingTimeInterval(timeout)
        var last: Spot?
        var restingSince = Date()
        while Date() < deadline {
            try? await Task.sleep(for: .milliseconds(5))
            // Not there in the middle of a redraw.
            guard let now = currentPrompt() else { last = nil; continue }
            let spot = Spot(row: cursor.row - now.rows.lowerBound, col: cursor.col)
            if spot != last {
                last = spot
                restingSince = Date()
            } else if spot != before, Date().timeIntervalSince(restingSince) > 0.025 {
                return true
            }
        }
        return false
    }

    /// Goes to the start of the shell's command line and returns where that is.
    private func shellTextStart() async -> Spot? {
        guard let prompt = currentPrompt(), prompt.kind == .shell else { return nil }
        let start = cursor
        view.send(txt: "\u{01}")
        // No movement means the cursor was there already.
        _ = await cursorMoved(from: start, of: prompt, timeout: 0.15)
        return cursor
    }

    // MARK: - Mouse

    private func spot(at event: NSEvent, nearestEdge: Bool) -> Spot {
        let cell = view.caretFrame.size
        let point = view.convert(event.locationInWindow, from: nil)
        let col = point.x / cell.width
        return Spot(row: Int((view.frame.height - point.y) / cell.height), col: Int(nearestEdge ? col.rounded() : col))
    }

    /// Whether the mouse is over the text being edited.
    func isOverPromptText(_ event: NSEvent) -> Bool {
        guard let prompt = currentPrompt() else { return false }
        let clicked = spot(at: event, nearestEdge: false)
        return prompt.rows.contains(clicked.row) && clicked.col >= prompt.left
            && clicked.col < textEnd(row: clicked.row, in: prompt)
    }

    /// A plain click: puts the cursor where it was clicked, if that is in the prompt.
    func click(_ event: NSEvent) {
        guard !isBusy, let prompt = currentPrompt() else { return }
        let clicked = spot(at: event, nearestEdge: true)
        guard prompt.rows.contains(clicked.row) else { return }
        var goal = clamp(clicked, to: prompt)
        // The cursor can't go inside a placeholder; take the nearer side.
        if let item = placeholders(in: prompt).first(where: { $0.start < goal && goal < $0.end }) {
            let isNearStart = item.start.row == item.end.row
                ? goal.col - item.start.col < item.end.col - goal.col
                : goal.row == item.start.row
            goal = isNearStart ? item.start : item.end
        }
        guard goal != cursor else { return }
        perform { [self] in
            var target = Spot(row: goal.row - prompt.rows.lowerBound, col: goal.col)
            if prompt.kind == .shell {
                guard let start = await shellTextStart() else { return }
                target = max(target, Spot(row: start.row - prompt.rows.lowerBound, col: start.col))
            }
            _ = await move(to: target)
        }
    }

    /// A triple click: selects everything in the prompt, if that is where it was.
    func tripleClick(_ event: NSEvent) {
        guard let prompt = currentPrompt(), prompt.rows.contains(spot(at: event, nearestEdge: false).row) else { return }
        if isBusy {
            selectsAllNext = true
        } else {
            selectAll()
        }
    }

    // MARK: - Selection

    /// Cmd+A. Returns false when there is no prompt with text in it to select.
    @discardableResult
    func selectAll() -> Bool {
        guard !isBusy, let prompt = currentPrompt() else { return false }
        let range = textRange(of: prompt)
        guard range.start < range.end else { return false }
        if prompt.kind == .claude {
            select(range.start, range.end)
            return true
        }
        perform { [self] in
            guard let start = await shellTextStart(), let prompt = currentPrompt() else { return }
            let end = textRange(of: prompt).end
            if start < end { select(start, end) }
        }
        return true
    }

    /// SwiftTerm only lets the mouse select, so this drags over the text.
    private func select(_ start: Spot, _ end: Spot) {
        let cell = view.caretFrame.size
        func mouse(_ type: NSEvent.EventType, _ spot: Spot) -> NSEvent? {
            let point = NSPoint(x: (CGFloat(spot.col) + 0.5) * cell.width,
                                y: view.frame.height - (CGFloat(spot.row) + 0.5) * cell.height)
            return NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [],
                                      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window?.windowNumber ?? 0,
                                      context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        }
        guard let down = mouse(.leftMouseDown, start), let from = mouse(.leftMouseDragged, start),
              let to = mouse(.leftMouseDragged, end) else { return }
        view.selectNone()
        view.mouseDown(with: down)
        view.mouseDragged(with: from)
        view.mouseDragged(with: to)
    }

    /// The selected part of the prompt, or nil when the selection is empty or not (entirely)
    /// in the prompt.
    private func selectedRange(in prompt: Prompt) -> (start: Spot, end: Spot)? {
        guard view.selectionActive, let ends = view.selectionEnds else { return nil }
        let top = terminal.getTopVisibleRow()
        let a = Spot(row: ends.0.row - top, col: ends.0.col)
        let b = Spot(row: ends.1.row - top, col: ends.1.col)
        guard prompt.rows.contains(a.row), prompt.rows.contains(b.row) else { return nil }
        var start = clamp(min(a, b), to: prompt)
        var end = clamp(max(a, b), to: prompt)
        guard start < end else { return nil }
        // The cursor can't go inside a placeholder, so selecting part of one means all of it.
        for item in placeholders(in: prompt) where item.start < end && start < item.end {
            start = min(start, item.start)
            end = max(end, item.end)
        }
        return (start, end)
    }

    var hasSelection: Bool {
        currentPrompt().flatMap(selectedRange) != nil
    }

    /// Deletes the selected text, then runs `completion`.
    func deleteSelection(then completion: (() -> Void)? = nil) {
        guard !isBusy, let prompt = currentPrompt(), let range = selectedRange(in: prompt) else {
            completion?()
            return
        }
        let top = prompt.rows.lowerBound
        var start = Spot(row: range.start.row - top, col: range.start.col)
        let end = Spot(row: range.end.row - top, col: range.end.col)
        view.selectNone()
        perform { [self] in
            if prompt.kind == .shell {
                guard let textStart = await shellTextStart() else { return }
                start = max(start, Spot(row: textStart.row - top, col: textStart.col))
            }
            // Going to one end and then the other counts the characters in between exactly.
            guard start < end, await move(to: start) != nil, let count = await move(to: end), count > 0 else { return }
            let before = cursor
            if prompt.kind == .shell {
                // One Backspace with a count (Esc before each digit) instead of many, so that
                // one undo brings everything back. Claude Code groups them by itself.
                view.send(txt: String(count).map { "\u{1b}\($0)" }.joined() + "\u{7f}")
            } else {
                view.send(txt: String(repeating: "\u{7f}", count: count))
            }
            _ = await cursorMoved(from: before, of: prompt)
            completion?()
        }
    }

    /// Moves the cursor to one end of the selection, as ← and → do in a text field.
    func collapseSelection(toStart: Bool) {
        guard !isBusy, let prompt = currentPrompt(), let range = selectedRange(in: prompt) else { return }
        let spot = toStart ? range.start : range.end
        view.selectNone()
        perform { [self] in _ = await move(to: Spot(row: spot.row - prompt.rows.lowerBound, col: spot.col)) }
    }

    // MARK: - Holding keys back during an edit

    private func perform(_ edit: @escaping () async -> Void) {
        isBusy = true
        // Holds on to the view: its tab can be closed before the edit is done.
        Task { @MainActor [self, view] in
            await edit()
            isBusy = false
            if selectsAllNext {
                selectsAllNext = false
                selectAll()
            }
            // One of these can start another edit; the rest then wait for that one.
            while !isBusy, !heldEvents.isEmpty {
                view.replay(heldEvents.removeFirst())
            }
        }
    }

    func hold(_ event: NSEvent) {
        heldEvents.append(event)
    }
}

private extension BufferLine {
    /// `isWrapped` isn't public in SwiftTerm.
    var isWrappedRow: Bool {
        Mirror(reflecting: self).children.first { $0.label == "isWrapped" }?.value as? Bool ?? false
    }
}

extension TerminalView {
    /// The ends of the selection in buffer coordinates, in the order they were made. Read by
    /// reflection because SwiftTerm only exposes the selected text; nil if that stops working.
    var selectionEnds: (Position, Position)? {
        var mirror: Mirror? = Mirror(reflecting: self)
        while let current = mirror, current.subjectType != TerminalView.self { mirror = current.superclassMirror }
        guard let value = mirror?.children.first(where: { $0.label == "selection" })?.value else { return nil }
        // An implicitly unwrapped optional: look inside it.
        let service = Mirror(reflecting: value).children.first { $0.label == "some" }?.value ?? value
        let fields = Mirror(reflecting: service).children
        guard let start = fields.first(where: { $0.label == "start" })?.value as? Position,
              let end = fields.first(where: { $0.label == "end" })?.value as? Position else { return nil }
        return (start, end)
    }
}
