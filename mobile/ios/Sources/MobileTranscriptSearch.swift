import Foundation

/// Pure in-conversation search matching and match-index navigation.
enum MobileTranscriptSearch {
    /// One searchable transcript entry identified by its scroll target id.
    struct Entry: Equatable {
        let id: String
        let text: String
    }

    /// Returns entry identifiers whose text matches the trimmed query case-insensitively.
    /// - Parameters:
    ///   - entries: ordered transcript entries.
    ///   - query: raw search text.
    /// - Returns: ordered matching entry identifiers; empty when the query is blank.
    static func matchIDs(in entries: [Entry], query: String) -> [String] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        return entries.compactMap { entry in
            entry.text.localizedCaseInsensitiveContains(needle) ? entry.id : nil
        }
    }

    /// Advances the active match index forward or backward with wrap-around.
    /// - Parameters:
    ///   - current: current zero-based match index.
    ///   - delta: `+1` for next, `-1` for previous.
    ///   - count: total number of matches.
    /// - Returns: wrapped index, or `0` when there are no matches.
    static func steppedIndex(current: Int, delta: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let normalized = ((current % count) + count) % count
        return (((normalized + delta) % count) + count) % count
    }

    /// Formats a 1-based match counter (`2 / 7`), or `0 / 0` when empty.
    /// - Parameters:
    ///   - index: zero-based active match index.
    ///   - count: total matches.
    /// - Returns: compact status label for the search bar.
    static func counterText(index: Int, count: Int) -> String {
        guard count > 0 else { return "无匹配" }
        let safe = min(max(0, index), count - 1)
        return "\(safe + 1) / \(count)"
    }
}
