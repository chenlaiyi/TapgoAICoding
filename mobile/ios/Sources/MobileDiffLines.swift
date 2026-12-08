import Foundation

/// Computes old/new line numbers for unified diff hunks so mobile code diffs render a readable gutter.
enum MobileDiffLines {
    /// Classification of one unified diff row.
    enum Kind: Equatable {
        case added
        case deleted
        case context
        case meta
    }

    /// One numbered diff row ready for display.
    struct Row: Equatable {
        let oldLine: Int?
        let newLine: Int?
        let kind: Kind
        let text: String
    }

    /// Walks one hunk's raw unified diff lines and assigns old/new line numbers.
    /// - Parameters:
    ///   - oldStart: 1-based starting line in the previous revision.
    ///   - newStart: 1-based starting line in the next revision.
    ///   - lines: unified diff lines prefixed with `+`, `-`, ` `, or `\`.
    /// - Returns: numbered diff rows in display order.
    static func rows(oldStart: Int, newStart: Int, lines: [String]) -> [Row] {
        var oldCursor = max(1, oldStart)
        var newCursor = max(1, newStart)
        return lines.map { line in
            if line.hasPrefix("+") {
                defer { newCursor += 1 }
                return Row(oldLine: nil, newLine: newCursor, kind: .added, text: line)
            }
            if line.hasPrefix("-") {
                defer { oldCursor += 1 }
                return Row(oldLine: oldCursor, newLine: nil, kind: .deleted, text: line)
            }
            if line.hasPrefix("\\") {
                return Row(oldLine: nil, newLine: nil, kind: .meta, text: line)
            }
            defer {
                oldCursor += 1
                newCursor += 1
            }
            return Row(oldLine: oldCursor, newLine: newCursor, kind: .context, text: line)
        }
    }

    /// Formats a line-number gutter cell padded to a fixed character width.
    /// - Parameters:
    ///   - number: optional 1-based line number.
    ///   - width: minimum width in characters.
    /// - Returns: right-aligned digits or blank spaces.
    static func gutterText(_ number: Int?, width: Int) -> String {
        let raw = number.map(String.init) ?? ""
        if raw.count >= width { return raw }
        return String(repeating: " ", count: width - raw.count) + raw
    }

    /// Minimum digit width needed across all hunks in one diff.
    /// - Parameter maxLine: highest line number appearing in the diff.
    /// - Returns: character count between 2 and 6.
    static func gutterWidth(maxLine: Int) -> Int {
        min(6, max(2, String(max(1, maxLine)).count))
    }
}
