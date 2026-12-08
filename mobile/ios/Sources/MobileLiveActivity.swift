import ActivityKit
import Foundation

/// Publishes active and recent Host tasks as a Live Activity on the Lock Screen and Dynamic Island.
@available(iOS 16.1, *)
@MainActor
enum MobileLiveActivity {
    private static var current: Activity<DshTaskActivityAttributes>?
    private static var currentComputerName: String = ""
    private static var lastPublishedState: DshTaskActivityAttributes.ContentState?
    private static var lastPublishedAt: Date = .distantPast
    private static var tokenTask: Task<Void, Never>?
    private static var cachedComputerName: String = ""
    private static var cachedSessions: [MobileLiveActivityFormatting.SessionEntry] = []
    private static var activeChatSessionId: String?
    /// Local updates stay fresh for five minutes; APNs pushes from Host refresh this window independently.
    private static let localFreshnessSeconds: TimeInterval = 300
    /// Minimum interval between detail-only text updates while streaming tokens.
    private static let detailThrottleSeconds: TimeInterval = 2.0

    /// Receives the per-activity push token and the activity it belongs to.
    static var registrar: ((String, String) async -> Void)?
    /// Drops one activity's registration when it ends.
    static var unregisterer: ((String) async -> Void)?

    /// Caches the active computer's session list from Home so the Lock Screen shows task count and recent checkmarks.
    /// Also mirrors running background tasks even when the user stays on the Home screen.
    static func syncHostSessions(computerName: String,
                                 sessions: [MobileLiveActivityFormatting.SessionEntry]) {
        cachedComputerName = computerName.trimmingCharacters(in: .whitespacesAndNewlines)
        cachedSessions = sessions

        // While inside an active chat stream, let the chat view own detail/timer updates.
        guard activeChatSessionId == nil else { return }

        let running = sessions
            .filter(\.running)
            .sorted { $0.updatedAt > $1.updatedAt }
        guard let featured = running.first else {
            if current != nil { end() }
            return
        }
        let startedEpoch = featured.updatedAt > 1_000_000_000_000
            ? featured.updatedAt / 1000
            : featured.updatedAt
        let startedDate = startedEpoch > 0 ? Date(timeIntervalSince1970: startedEpoch) : Date()
        showInternal(computerName: cachedComputerName,
                     sessionId: featured.sessionId,
                     sessionTitle: featured.title,
                     project: featured.project,
                     startedAt: startedDate,
                     detail: "正在电脑端运行任务…",
                     running: true,
                     activeCount: running.count)
    }

    /// Starts the activity for a running chat turn, or refreshes the existing one with latest detail & recent tasks.
    static func show(computerName: String = "",
                     sessionId: String? = nil,
                     sessionTitle: String,
                     project: String,
                     startedAt: Date,
                     detail: String) {
        activeChatSessionId = sessionId
        let trimmedComputer = computerName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedComputer = trimmedComputer.isEmpty ? cachedComputerName : trimmedComputer
        if !trimmedComputer.isEmpty { cachedComputerName = trimmedComputer }

        let otherRunningCount = cachedSessions.filter { entry in
            entry.running && entry.sessionId != sessionId
        }.count
        let totalActive = 1 + otherRunningCount

        showInternal(computerName: resolvedComputer,
                     sessionId: sessionId,
                     sessionTitle: sessionTitle,
                     project: project,
                     startedAt: startedAt,
                     detail: detail,
                     running: true,
                     activeCount: totalActive)
    }

    /// Called when leaving a chat view; preserves the Live Activity if this or another session is still running.
    static func leaveChat(sessionId: String, stillRunning: Bool) {
        if activeChatSessionId == sessionId {
            activeChatSessionId = nil
        }
        let hasRunning = stillRunning || cachedSessions.contains(where: { $0.running && $0.sessionId != sessionId })
        if !hasRunning {
            end()
        }
    }

    /// Ends every activity this app owns, including one left over from an earlier launch.
    static func end() {
        activeChatSessionId = nil
        tokenTask?.cancel()
        tokenTask = nil
        for activity in Activity<DshTaskActivityAttributes>.activities {
            let id = activity.id
            if let unregisterer { Task { await unregisterer(id) } }
            end(activity)
        }
        current = nil
        currentComputerName = ""
        lastPublishedState = nil
        lastPublishedAt = .distantPast
    }

    private static func showInternal(computerName: String,
                                     sessionId: String?,
                                     sessionTitle: String,
                                     project: String,
                                     startedAt: Date,
                                     detail: String,
                                     running: Bool,
                                     activeCount: Int) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let safeTitle = MobileLiveActivityFormatting.compactSingleLine(
            sessionTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "点点够终端" : sessionTitle,
            maxLength: 60)
        let safeDetail = MobileLiveActivityFormatting.compactSingleLine(detail, maxLength: 96)
        let safeComputer = MobileLiveActivityFormatting.compactSingleLine(computerName, maxLength: 40)
        let recentRows = MobileLiveActivityFormatting.secondaryRows(
            from: cachedSessions,
            excludingSessionId: sessionId,
            limit: 2)

        let state = DshTaskActivityAttributes.ContentState(
            startedAt: startedAt.timeIntervalSince1970,
            detail: safeDetail,
            running: running,
            sessionTitle: safeTitle,
            activeTaskCount: activeCount,
            recentTasks: recentRows)

        if let activity = current {
            if !safeComputer.isEmpty && safeComputer != currentComputerName {
                end(activity)
                current = nil
                lastPublishedState = nil
            } else {
                if let previous = lastPublishedState {
                    if previous == state { return }
                    let onlyDetailChanged = previous.running == state.running
                        && previous.sessionTitle == state.sessionTitle
                        && previous.activeTaskCount == state.activeTaskCount
                        && previous.recentTasks == state.recentTasks
                        && abs(previous.startedAt - state.startedAt) < 1
                    if onlyDetailChanged && Date().timeIntervalSince(lastPublishedAt) < detailThrottleSeconds {
                        return
                    }
                }
                lastPublishedState = state
                lastPublishedAt = Date()
                publish(state, to: activity)
                return
            }
        }

        let attributes = DshTaskActivityAttributes(
            sessionTitle: safeTitle,
            project: MobileLiveActivityFormatting.compactSingleLine(project, maxLength: 32),
            computerName: safeComputer)
        let staleDate = Date().addingTimeInterval(localFreshnessSeconds)
        let requested: Activity<DshTaskActivityAttributes>?
        if #available(iOS 16.2, *) {
            requested = try? Activity.request(attributes: attributes,
                                              content: ActivityContent(state: state, staleDate: staleDate),
                                              pushType: .token)
        } else {
            requested = try? Activity.request(attributes: attributes, contentState: state, pushType: .token)
        }
        current = requested
        currentComputerName = safeComputer
        lastPublishedState = state
        lastPublishedAt = Date()
        if let requested { observePushToken(of: requested) }
    }

    /// Streams ActivityKit push tokens to the paired Host so background updates keep working.
    /// - Parameter activity: activity whose token changes.
    private static func observePushToken(of activity: Activity<DshTaskActivityAttributes>) {
        tokenTask?.cancel()
        guard #available(iOS 16.2, *) else { return }
        tokenTask = Task {
            for await token in activity.pushTokenUpdates {
                let hex = token.map { String(format: "%02x", $0) }.joined()
                if let registrar { await registrar(hex, activity.id) }
            }
        }
    }

    private static func publish(_ state: DshTaskActivityAttributes.ContentState,
                                to activity: Activity<DshTaskActivityAttributes>) {
        let staleDate = Date().addingTimeInterval(localFreshnessSeconds)
        if #available(iOS 16.2, *) {
            Task { await activity.update(ActivityContent(state: state, staleDate: staleDate)) }
        } else {
            Task { await activity.update(using: state) }
        }
    }

    private static func end(_ activity: Activity<DshTaskActivityAttributes>) {
        if #available(iOS 16.2, *) {
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
        } else {
            Task { await activity.end(dismissalPolicy: .immediate) }
        }
    }
}
