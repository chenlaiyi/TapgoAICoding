import ActivityKit
import SwiftUI
import WidgetKit

@main
struct DshMobileWidgets: WidgetBundle {
    var body: some Widget {
        DshTaskLiveActivityWidget()
    }
}

/// Live Activity for active and recent Host tasks across the Lock Screen and Dynamic Island.
struct DshTaskLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DshTaskActivityAttributes.self) { context in
            LockScreenTaskView(context: context)
                .activityBackgroundTint(Color.black.opacity(0.48))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let title = effectiveTitle(context)
            let computer = effectiveComputerName(context)
            let stale = activityIsStale(context)
            let detail = statusDetail(detail: context.state.detail,
                                      running: context.state.running,
                                      isStale: stale)
            let startedAt = Date(timeIntervalSince1970: context.state.startedAt)
            let count = effectiveActiveCount(context)

            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        WidgetBrandLogo(size: 22, running: context.state.running)
                        Text(computer)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.85))
                            .lineLimit(1)
                    }
                    .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    TaskElapsedBadge(startedAt: startedAt,
                                     running: context.state.running,
                                     isStale: stale,
                                     alignment: .trailing)
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(expandedTimerColor(running: context.state.running, isStale: stale))
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if context.state.running && count > 1 {
                                Text("\(count) 个任务")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.65))
                                    .lineLimit(1)
                            }
                        }
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
                    .padding(.top, 2)
                }
            } compactLeading: {
                WidgetBrandLogo(size: 20, running: context.state.running)
                    .accessibilityLabel(context.state.running ? "点点够正在运行" : "点点够已完成")
            } compactTrailing: {
                TaskElapsedBadge(startedAt: startedAt,
                                 running: context.state.running,
                                 isStale: stale,
                                 alignment: .trailing)
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(expandedTimerColor(running: context.state.running, isStale: stale))
            } minimal: {
                WidgetBrandLogo(size: 20, running: context.state.running)
                    .accessibilityLabel(context.state.running ? "点点够正在运行" : "点点够已完成")
            }
        }
    }
}

private func activityIsStale(_ context: ActivityViewContext<DshTaskActivityAttributes>) -> Bool {
    if #available(iOS 16.2, *) {
        return context.isStale
    }
    return false
}

private func effectiveTitle(_ context: ActivityViewContext<DshTaskActivityAttributes>) -> String {
    let dynamicTitle = context.state.sessionTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !dynamicTitle.isEmpty { return dynamicTitle }
    let staticTitle = context.attributes.sessionTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    return staticTitle.isEmpty ? "点点够终端" : staticTitle
}

private func effectiveComputerName(_ context: ActivityViewContext<DshTaskActivityAttributes>) -> String {
    let host = context.attributes.computerName.trimmingCharacters(in: .whitespacesAndNewlines)
    if !host.isEmpty { return host }
    let project = context.attributes.project.trimmingCharacters(in: .whitespacesAndNewlines)
    return project.isEmpty ? "点点够终端" : project
}

private func effectiveActiveCount(_ context: ActivityViewContext<DshTaskActivityAttributes>) -> Int {
    if !context.state.running { return 0 }
    return max(1, context.state.activeTaskCount ?? 1)
}

private func statusDetail(detail: String, running: Bool, isStale: Bool) -> String {
    let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
    if !running {
        return trimmed.isEmpty ? "任务已完成" : trimmed
    }
    if isStale {
        return trimmed.isEmpty ? "点按查看最新进度" : trimmed
    }
    return trimmed.isEmpty ? "正在运行…" : trimmed
}

private func expandedTimerColor(running: Bool, isStale: Bool) -> Color {
    if !running { return .green }
    if isStale { return .orange }
    return .white.opacity(0.85)
}

/// Renders the Tapgo mascot app logo across Dynamic Island and Lock Screen Live Activity slots.
private struct WidgetBrandLogo: View {
    let size: CGFloat
    let running: Bool
    var dimmed = false

    var body: some View {
        let radius = size * 0.24
        Image("WidgetLogo")
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
            )
            .opacity(dimmed ? 0.72 : 1)
            .overlay(alignment: .bottomTrailing) {
                if !running {
                    let badgeSize = max(8, round(size * 0.42))
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: badgeSize, weight: .bold))
                        .foregroundStyle(.green)
                        .background(Circle().fill(Color.black).padding(-1))
                        .offset(x: 2, y: 2)
                }
            }
    }
}

/// Subtle leading indicator aligned in the 22pt icon column next to the featured task.
private struct FeaturedTaskIndicator: View {
    let running: Bool
    let isStale: Bool
    let dimmed: Bool

    var body: some View {
        if !running {
            Image(systemName: "checkmark")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.green.opacity(dimmed ? 0.65 : 0.92))
        } else {
            let tint: Color = isStale ? .orange : .cyan
            ZStack {
                Circle()
                    .fill(tint.opacity(dimmed ? 0.12 : 0.24))
                    .frame(width: 12, height: 12)
                Circle()
                    .fill(tint.opacity(dimmed ? 0.65 : 0.95))
                    .frame(width: 6, height: 6)
            }
        }
    }
}

/// Codex-inspired multi-row Lock Screen card: computer header + featured active task + up to two recent tasks.
private struct LockScreenTaskView: View {
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    let context: ActivityViewContext<DshTaskActivityAttributes>

    private let iconColumnWidth: CGFloat = 22
    private let columnSpacing: CGFloat = 10

    var body: some View {
        let computer = effectiveComputerName(context)
        let title = effectiveTitle(context)
        let stale = activityIsStale(context)
        let detail = statusDetail(detail: context.state.detail,
                                  running: context.state.running,
                                  isStale: stale)
        let startedAt = Date(timeIntervalSince1970: context.state.startedAt)
        let activeCount = effectiveActiveCount(context)
        let recentTasks = Array((context.state.recentTasks ?? []).prefix(2))
        let countLabel = context.state.running ? "\(activeCount) 个任务" : "已完成"

        VStack(alignment: .leading, spacing: 10) {
            // Row 1: App mascot + computer name + active task count
            HStack(alignment: .center, spacing: columnSpacing) {
                WidgetBrandLogo(size: iconColumnWidth, running: context.state.running, dimmed: isLuminanceReduced)
                Text(computer)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(isLuminanceReduced ? 0.56 : 0.72))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(countLabel)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.white.opacity(isLuminanceReduced ? 0.50 : 0.66))
                    .lineLimit(1)
            }

            // Row 2: Featured active task (title + clean elapsed timer, plus live progress line)
            HStack(alignment: .top, spacing: columnSpacing) {
                FeaturedTaskIndicator(running: context.state.running, isStale: stale, dimmed: isLuminanceReduced)
                    .frame(width: iconColumnWidth, height: 19)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white.opacity(isLuminanceReduced ? 0.80 : 0.98))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        TaskElapsedBadge(startedAt: startedAt,
                                         running: context.state.running,
                                         isStale: stale,
                                         alignment: .trailing)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(context.state.running
                                             ? (stale ? Color.orange.opacity(0.9) : Color.white.opacity(isLuminanceReduced ? 0.54 : 0.72))
                                             : Color.green.opacity(0.9))
                    }
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(isLuminanceReduced ? 0.52 : 0.74))
                        .lineLimit(1)
                }
            }

            // Rows 3-4: Secondary running or recently completed tasks with aligned leading checkmarks
            if !recentTasks.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(Array(recentTasks.enumerated()), id: \.offset) { _, row in
                        HStack(alignment: .center, spacing: columnSpacing) {
                            Group {
                                if row.running {
                                    Circle()
                                        .fill(Color.cyan.opacity(isLuminanceReduced ? 0.60 : 0.90))
                                        .frame(width: 6, height: 6)
                                } else {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.white.opacity(isLuminanceReduced ? 0.45 : 0.68))
                                }
                            }
                            .frame(width: iconColumnWidth)

                            Text(row.title)
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(isLuminanceReduced ? 0.62 : 0.88))
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            if row.running, let rowStart = row.startedAt, rowStart > 0 {
                                TaskElapsedBadge(startedAt: Date(timeIntervalSince1970: rowStart),
                                                 running: true,
                                                 isStale: stale,
                                                 alignment: .trailing)
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.white.opacity(isLuminanceReduced ? 0.46 : 0.64))
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }
}

/// Bounded elapsed timer clamped with a hidden reference width so SwiftUI never blows out Live Activity layout.
private struct TaskElapsedBadge: View {
    let startedAt: Date
    let running: Bool
    let isStale: Bool
    var alignment: Alignment = .trailing

    var body: some View {
        if !running {
            Text("已完成")
                .lineLimit(1)
        } else if isStale {
            Text("待查看")
                .lineLimit(1)
        } else {
            let safeStart = min(startedAt, Date())
            let boundedEnd = safeStart.addingTimeInterval(24 * 60 * 60)
            let textAlignment: TextAlignment = alignment == .trailing ? .trailing : .center
            Text("00:00")
                .hidden()
                .overlay(alignment: alignment) {
                    Text(timerInterval: safeStart...boundedEnd, countsDown: false)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .multilineTextAlignment(textAlignment)
                }
        }
    }
}
