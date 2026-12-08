import ActivityKit
import Foundation

/// Content shared by the app and its widget extension for Live Activities on Lock Screen and Dynamic Island.
@available(iOS 16.1, *)
struct DshTaskActivityAttributes: ActivityAttributes {
    /// One secondary task row rendered below the featured active task on the Lock Screen.
    struct TaskRow: Codable, Hashable {
        var title: String
        var running: Bool
        var startedAt: Double?

        init(title: String, running: Bool, startedAt: Double? = nil) {
            self.title = title
            self.running = running
            self.startedAt = startedAt
        }
    }

    /// Snapshot rendered on the Lock Screen and in the Dynamic Island.
    /// Extra fields beyond `startedAt`, `detail`, and `running` stay optional so Host APNs pushes remain compatible.
    struct ContentState: Codable, Hashable {
        /// Turn start in epoch seconds, shared with the Host's pushed state.
        var startedAt: Double
        /// Current work summary, such as a tool step or latest streaming progress snippet.
        var detail: String
        /// Whether the featured turn is still running.
        var running: Bool
        /// Optional updated title for the featured task.
        var sessionTitle: String?
        /// Total count of currently running tasks on this computer.
        var activeTaskCount: Int?
        /// Up to two additional running or recently completed tasks on the same computer.
        var recentTasks: [TaskRow]?

        init(startedAt: Double,
             detail: String,
             running: Bool,
             sessionTitle: String? = nil,
             activeTaskCount: Int? = nil,
             recentTasks: [TaskRow]? = nil) {
            self.startedAt = startedAt
            self.detail = detail
            self.running = running
            self.sessionTitle = sessionTitle
            self.activeTaskCount = activeTaskCount
            self.recentTasks = recentTasks
        }
    }

    /// Session title reported by the Host.
    var sessionTitle: String
    /// Project label shown as fallback context.
    var project: String
    /// Display name of the paired computer shown in the Lock Screen header (e.g. `JKMac-mini`).
    var computerName: String

    init(sessionTitle: String, project: String, computerName: String = "") {
        self.sessionTitle = sessionTitle
        self.project = project
        self.computerName = computerName
    }
}

/// Pure formatting helpers shared between the app and tests for compact, bounded Live Activity payloads.
enum MobileLiveActivityFormatting {
    struct SessionEntry: Equatable {
        let sessionId: String
        let title: String
        let project: String
        let running: Bool
        let updatedAt: Double
    }

    /// Collapses whitespace and bounds text length so ActivityKit payloads stay compact and single-line friendly.
    static func compactSingleLine(_ raw: String, maxLength: Int) -> String {
        let collapsed = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > maxLength, maxLength > 1 else { return collapsed }
        return String(collapsed.prefix(maxLength - 1)) + "…"
    }

    /// Strips light Markdown syntax prefixes from a streaming text chunk for Lock Screen preview clarity.
    static func cleanMarkdownLine(_ raw: String) -> String {
        let lines = raw
            .split(whereSeparator: \.isNewline)
            .map { line -> String in
                var value = String(line).trimmingCharacters(in: .whitespaces)
                while value.hasPrefix("#") || value.hasPrefix(">") || value.hasPrefix("-") || value.hasPrefix("*") {
                    value = String(value.dropFirst()).trimmingCharacters(in: .whitespaces)
                }
                value = value.replacingOccurrences(of: "**", with: "")
                value = value.replacingOccurrences(of: "__", with: "")
                value = value.replacingOccurrences(of: "`", with: "")
                return value.trimmingCharacters(in: .whitespaces)
            }
            .filter { !$0.isEmpty && !$0.hasPrefix("```") }
        guard let last = lines.last else { return "" }
        return compactSingleLine(last, maxLength: 96)
    }

    /// Chooses the most informative one-line live progress summary for the Lock Screen card.
    static func liveDetail(activeToolLine: String?,
                           liveAssistantText: String,
                           liveReasoning: String,
                           lastToolLine: String?) -> String {
        if let activeToolLine, !activeToolLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return compactSingleLine(activeToolLine, maxLength: 96)
        }
        let assistantSnippet = cleanMarkdownLine(liveAssistantText)
        if !assistantSnippet.isEmpty {
            return assistantSnippet
        }
        let reasoningSnippet = cleanMarkdownLine(liveReasoning)
        if !reasoningSnippet.isEmpty {
            return reasoningSnippet
        }
        if let lastToolLine, !lastToolLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return compactSingleLine(lastToolLine, maxLength: 96)
        }
        return ""
    }

    /// Selects up to `limit` secondary tasks (other running tasks first, then most recently updated completed tasks).
    @available(iOS 16.1, *)
    static func secondaryRows(from sessions: [SessionEntry],
                              excludingSessionId: String?,
                              limit: Int = 2) -> [DshTaskActivityAttributes.TaskRow] {
        guard limit > 0 else { return [] }
        let candidates = sessions.filter { entry in
            if let excludingSessionId, entry.sessionId == excludingSessionId { return false }
            return !entry.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let ordered = candidates.sorted { lhs, rhs in
            if lhs.running != rhs.running { return lhs.running }
            return lhs.updatedAt > rhs.updatedAt
        }
        return ordered.prefix(limit).map { entry in
            DshTaskActivityAttributes.TaskRow(
                title: compactSingleLine(entry.title, maxLength: 56),
                running: entry.running,
                startedAt: entry.running ? (entry.updatedAt > 1_000_000_000_000 ? entry.updatedAt / 1000 : entry.updatedAt) : nil
            )
        }
    }
}
