import Foundation

/// Undoes the hard line breaks a TUI (Claude Code) inserts when it wraps text to
/// the terminal width, so multi-line selections paste as real paragraphs.
///
/// The terminal can't tell those breaks from intended ones: Claude Code moves
/// the cursor itself instead of letting the terminal soft-wrap. So this guesses,
/// and the result is shown in an editor (`SmartCopyEditor`) for the user to fix.
///
/// A break between two lines is removed when all of these hold:
/// - both lines have text and we're not inside a ``` fence;
/// - the next line doesn't start a new block (list item, heading, quote, table,
///   box drawing, fence);
/// - the next line is indented exactly where a continuation of this line would
///   be (same indent, or aligned after this line's list marker / ⏺ gutter);
/// - the next line's first word would not have fit on this line, judged against
///   the widest line in the selection, and that width is close to the terminal
///   width (so short, deliberate lines are never joined).
enum SmartCopy {
    /// How far below the terminal width the widest selected line may be and
    /// still count as "text was wrapped at the edge". Covers the TUI's own
    /// right padding plus a long word that didn't fit.
    static let edgeSlack = 16

    static func unwrap(_ text: String, columns: Int) -> String {
        var lines = text.components(separatedBy: "\n").map { trimTrailing($0) }
        guard lines.count > 1 else { return text }

        // Claude Code prefixes each response with a "⏺ " gutter; drop it.
        lines = lines.map { stripGutterMarker($0) }

        let widest = lines.filter { $0.count <= columns }.map(\.count).max() ?? 0
        let wrapWidth: Int? = widest >= columns - edgeSlack ? widest : nil

        // Each output line remembers the length of its last on-screen row, which
        // is what decides whether the following row was a wrap.
        var output: [(text: String, lastRow: Int)] = []
        var inFence = false
        for line in lines {
            let body = line.drop(while: { $0 == " " })
            let isFence = body.hasPrefix("```") || body.hasPrefix("~~~")

            if let wrapWidth, !inFence, !isFence, let previous = output.last,
               shouldJoin(previous.text, lastRow: previous.lastRow, line, wrapWidth: wrapWidth,
                          isFirst: output.count == 1) {
                output[output.count - 1] = (previous.text + " " + body, line.count)
            } else {
                output.append((line, line.count))
            }
            if isFence { inFence.toggle() }
        }

        return dedent(output.map(\.text)).joined(separator: "\n")
    }

    private static func shouldJoin(_ current: String, lastRow: Int, _ next: String, wrapWidth: Int, isFirst: Bool) -> Bool {
        let nextBody = next.drop(while: { $0 == " " })
        guard !current.allSatisfy({ $0 == " " }), !nextBody.isEmpty else { return false }
        guard !startsBlock(nextBody) else { return false }

        // `current` may already be several joined rows; its continuation indent
        // comes from where it started (list marker, gutter).
        // A selection that starts mid-line loses the first row's indentation, so
        // there the next row may sit anywhere within the response gutter.
        let startedMidLine = isFirst && indent(of: current) == 0 && listMarkerLength(current[...]) == nil
        if startedMidLine {
            guard indent(of: next) <= 4 else { return false }
        } else {
            guard indent(of: next) == continuationIndent(of: current) else { return false }
        }

        let firstWord = nextBody.prefix(while: { $0 != " " }).count
        return lastRow + 1 + firstWord > wrapWidth
    }

    private static func continuationIndent(of line: String) -> Int {
        let lead = indent(of: line)
        let body = line.dropFirst(lead)
        if let marker = listMarkerLength(body) {
            return lead + marker
        }
        return lead
    }

    /// Length of a leading list marker including the space after it, if any.
    private static func listMarkerLength(_ body: Substring) -> Int? {
        for bullet in ["- ", "* ", "• ", "+ "] where body.hasPrefix(bullet) {
            return bullet.count
        }
        let digits = body.prefix(while: { $0.isNumber })
        if !digits.isEmpty, digits.count <= 3 {
            let rest = body.dropFirst(digits.count)
            if rest.hasPrefix(". ") || rest.hasPrefix(") ") {
                return digits.count + 2
            }
        }
        return nil
    }

    private static func startsBlock(_ body: Substring) -> Bool {
        if listMarkerLength(body) != nil { return true }
        guard let first = body.first else { return false }
        if "#>|`~".contains(first) { return true }
        // Box-drawing characters (Claude Code panels, tables, the input box).
        if let scalar = first.unicodeScalars.first, (0x2500...0x257F).contains(scalar.value) { return true }
        return false
    }

    /// Removes the indentation shared by every non-blank line (the response
    /// gutter). The first line is skipped when it's less indented, because a
    /// selection often starts mid-line or right after the stripped ⏺ marker.
    private static func dedent(_ lines: [String]) -> [String] {
        let rest = lines.dropFirst().filter { !$0.allSatisfy({ $0 == " " }) }
        guard let common = rest.map({ indent(of: $0) }).min(), common > 0 else { return lines }
        return lines.enumerated().map { index, line in
            let remove = index == 0 ? min(common, indent(of: line)) : min(common, line.count)
            return String(line.dropFirst(remove))
        }
    }

    private static func stripGutterMarker(_ line: String) -> String {
        let lead = indent(of: line)
        let body = line.dropFirst(lead)
        guard body.hasPrefix("⏺ ") else { return line }
        // Keep the column: the marker plus its space become indentation.
        return String(repeating: " ", count: lead + 2) + body.dropFirst(2)
    }

    private static func indent(of line: String) -> Int {
        line.prefix(while: { $0 == " " }).count
    }

    private static func trimTrailing(_ line: String) -> String {
        var line = line
        while line.last == " " || line.last == "\t" || line.last == "\r" { line.removeLast() }
        return line
    }
}
