import AppKit
import SwiftTerm

/// Makes colored file and folder names in the output clickable.
///
/// SwiftTerm finds URLs and paths by their shape, which leaves out names without a slash
/// and most names with spaces. Programs color such names, though (Claude Code colors inline
/// code), so text of one color is taken as a name and looked up on disk. If it exists, its
/// cells get the same link data an OSC 8 hyperlink would leave there, and SwiftTerm
/// underlines it and reports clicks like for any other link.
enum FileNameLinks {
    /// How far from a name to look for the folder it is in, in rows above and below.
    private static let rowsAbove = 60
    private static let rowsBelow = 15
    /// How many pieces before and after the one under the pointer can belong to its name.
    private static let maxPieces = 8

    /// Neighboring cells of one color, without the blanks around them. A name can be in
    /// several pieces: it can be wrapped, and Claude Code colors the spaces in a name in a
    /// new reply, but not when it prints an older conversation again.
    private struct Piece {
        let row: Int
        let columns: Range<Int>
        let color: Attribute.Color
        let text: String
        /// Nothing else is in front of it or behind it in its row.
        let startsRow: Bool
        let endsRow: Bool

        /// Whether `next`, the piece after this one, could continue the same name.
        func continues(in next: Piece) -> Bool {
            guard color == next.color, color != .defaultColor else { return false }
            return row == next.row
                ? next.columns.lowerBound - columns.upperBound <= 1
                : row + 1 == next.row && endsRow && next.startsRow
        }
    }

    /// Links the name at a cell, if there is one and it leads somewhere.
    /// - Parameters:
    ///   - row: scroll-invariant row (see `Terminal.getScrollInvariantLine`).
    ///   - directory: the tab's working directory.
    /// - Returns: the columns of the text that was looked up, nil if there was none to look up.
    @discardableResult
    static func link(row: Int, column: Int, in terminal: Terminal, directory: String?) -> Range<Int>? {
        guard let line = terminal.getScrollInvariantLine(row: row), column >= 0, column < line.count,
              !line[column].hasPayload else { return nil }
        let inRow = pieces(inRow: row, of: terminal)
        // The space between two pieces counts as part of the first.
        guard let index = inRow.lastIndex(where: { $0.columns.lowerBound <= column }),
              column < inRow[index].columns.upperBound
                || (column == inRow[index].columns.upperBound && index + 1 < inRow.count && inRow[index].continues(in: inRow[index + 1])),
              inRow[index].color != .defaultColor else { return nil }

        let candidates = candidates(around: inRow[index], at: index, in: terminal)
        if let (name, path) = find(candidates, in: terminal, directory: directory) {
            // The link data is "parameters;URL", so a semicolon would end the URL.
            let url = URL(fileURLWithPath: path).absoluteString.replacingOccurrences(of: ";", with: "%3B")
            if let atom = TinyAtom.lookup(value: ";" + url) {
                for (row, pieces) in Dictionary(grouping: name, by: \.row) {
                    guard let line = terminal.getScrollInvariantLine(row: row) else { continue }
                    for column in pieces[0].columns.lowerBound..<pieces[pieces.count - 1].columns.upperBound {
                        line[column].setPayload(atom: atom)
                    }
                }
            }
        }
        return inRow[index].columns
    }

    /// Every stretch of pieces around `piece` that could be a name, longest first.
    private static func candidates(around piece: Piece, at index: Int, in terminal: Terminal) -> [[Piece]] {
        var before: [Piece] = []
        var current = (piece: piece, index: index)
        while before.count < maxPieces {
            let row = current.index > 0 ? current.piece.row : current.piece.row - 1
            let inRow = pieces(inRow: row, of: terminal)
            let previous = current.index > 0 ? current.index - 1 : inRow.count - 1
            guard previous >= 0, inRow[previous].continues(in: current.piece) else { break }
            before.insert(inRow[previous], at: 0)
            current = (inRow[previous], previous)
        }
        let all = before + continuation(of: piece, at: index, in: terminal)
        var result: [[Piece]] = []
        for start in 0...before.count {
            for end in before.count..<all.count { result.append(Array(all[start...end])) }
        }
        return result.sorted { $0.count > $1.count }
    }

    /// `piece` and the pieces after it that could continue its name.
    private static func continuation(of piece: Piece, at index: Int, in terminal: Terminal) -> [Piece] {
        var result = [piece]
        var index = index
        var inRow = pieces(inRow: piece.row, of: terminal)
        while result.count <= maxPieces {
            let last = result[result.count - 1]
            index += 1
            if index >= inRow.count {
                inRow = pieces(inRow: last.row + 1, of: terminal)
                index = 0
            }
            guard index < inRow.count, last.continues(in: inRow[index]) else { break }
            result.append(inRow[index])
        }
        return result
    }

    /// What a stretch of pieces reads as. A name is wrapped at a space, which is dropped, or
    /// in the middle of a long word.
    private static func texts(of pieces: [Piece]) -> [String] {
        let isWrapped = pieces[0].row != pieces[pieces.count - 1].row
        return (isWrapped ? [" ", ""] : [""]).map { wrap in
            var text = pieces[0].text
            for (piece, next) in zip(pieces, pieces.dropFirst()) {
                text += (piece.row == next.row ? " " : wrap) + next.text
            }
            return text
        }
    }

    private static func find(_ candidates: [[Piece]], in terminal: Terminal, directory: String?) -> (name: [Piece], path: String)? {
        let named = candidates.map { (pieces: $0, texts: texts(of: $0)) }
        func find(in directory: String) -> (name: [Piece], path: String)? {
            for candidate in named {
                for text in candidate.texts {
                    if let path = existingPath(text, in: directory) { return (candidate.pieces, path) }
                }
            }
            return nil
        }
        let usual = [directory, NSHomeDirectory()].compactMap { $0 }
        if let directory, let found = find(in: directory) { return found }
        guard let row = candidates.first?.first?.row else { return nil }
        for folder in foldersMentioned(near: row, in: terminal, relativeTo: usual) {
            if let found = find(in: folder) { return found }
        }
        return find(in: NSHomeDirectory())
    }

    /// Folders named around a row, nearest first, those above it before those below: output
    /// often names a folder once and then lists what is in it.
    private static func foldersMentioned(near row: Int, in terminal: Terminal, relativeTo directories: [String]) -> [String] {
        var folders: [String] = []
        let rows = Array((max(0, row - rowsAbove)...row).reversed()) + Array((row + 1)...(row + rowsBelow))
        for row in rows {
            let inRow = pieces(inRow: row, of: terminal)
            for (index, piece) in inRow.enumerated() where piece.color != .defaultColor {
                if index > 0, inRow[index - 1].continues(in: piece) { continue }
                let names = texts(of: continuation(of: piece, at: index, in: terminal))
                guard let path = names.lazy.flatMap({ name in directories.lazy.compactMap { existingPath(name, in: $0) } }).first else { continue }
                var isDirectory: ObjCBool = false
                FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
                let folder = isDirectory.boolValue ? path : (path as NSString).deletingLastPathComponent
                if !folders.contains(folder) { folders.append(folder) }
            }
        }
        return folders
    }

    private static func existingPath(_ name: String, in directory: String) -> String? {
        guard name.count <= 1024, name.contains(where: \.isLetter),
              case .file(let path) = LinkOpener.resolve(name, relativeTo: directory) else { return nil }
        return path
    }

    /// A row's text split where the color changes. Text in the default color is included,
    /// so what comes between two names is known, but is never a name itself.
    private static func pieces(inRow row: Int, of terminal: Terminal) -> [Piece] {
        guard row >= 0, let line = terminal.getScrollInvariantLine(row: row) else { return [] }
        let cells = line.getData().prefix(terminal.cols).map { cell -> (color: Attribute.Color, text: String) in
            let character = terminal.getCharacter(for: cell)
            // The second half of a wide character holds nothing of its own.
            if character == "\0" { return (cell.attribute.fg, cell.width == 0 ? "" : " ") }
            return (cell.attribute.fg, String(character))
        }
        func isBlank(_ column: Int) -> Bool { cells[column].text == " " }
        guard let first = cells.indices.first(where: { !isBlank($0) }),
              let last = cells.indices.last(where: { !isBlank($0) }) else { return [] }

        var result: [Piece] = []
        var start = first
        while start <= last {
            let color = cells[start].color
            var end = start
            while end <= last, cells[end].color == color { end += 1 }
            if let from = (start..<end).first(where: { !isBlank($0) }), let to = (start..<end).last(where: { !isBlank($0) }) {
                result.append(Piece(row: row, columns: from..<(to + 1), color: color,
                                    text: cells[from...to].map(\.text).joined(),
                                    startsRow: from == first, endsRow: to == last))
            }
            start = end
        }
        return result
    }
}
