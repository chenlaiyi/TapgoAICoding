import SwiftUI

/// Finalized-message actions remain separate from the Markdown and live generation views.
struct MobileReplyActionsView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let text: String
    let timestamp: Double?
    let rating: MobileMessageFeedback.Rating?
    let feedbackEnabled: Bool
    let feedbackBusy: Bool
    let pendingRating: MobileMessageFeedback.Rating?
    let feedbackError: String?
    let forkEnabled: Bool
    let forkBusy: Bool
    let rate: (MobileMessageFeedback.Rating) -> Void
    let fork: () -> Void
    let retryFeedback: () -> Void
    var readAloudAvailable: Bool = false
    var readAloudPhase: MobileReadAloudPhase = .idle
    var toggleReadAloud: (() -> Void)? = nil
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if dynamicTypeSize.isAccessibilitySize {
                actionButtons
                timeLabel
            } else {
                HStack(spacing: 6) { actionButtons; timeLabel; Spacer(minLength: 0) }
            }
            if let feedbackError {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(feedbackError).font(.caption).foregroundStyle(.orange)
                    Button("刷新反馈", action: retryFeedback).font(.caption).frame(minHeight: 44)
                }
            }
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .milliseconds(1500))
            if !Task.isCancelled { copied = false }
        }
    }

    private var actionButtons: some View {
        HStack(spacing: 0) {
            Button {
                UIPasteboard.general.string = text
                MobileHaptics.impact(.light)
                copied = true
            } label: {
                Image(systemName: copied ? "checkmark" : "square.on.square")
                    .foregroundStyle(copied ? Color.green : Color.secondary)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(copied ? "已复制回复" : "复制回复")
            if (readAloudAvailable || readAloudPhase != .idle), let toggleReadAloud {
                Button {
                    toggleReadAloud()
                } label: {
                    ZStack {
                        switch readAloudPhase {
                        case .idle:
                            Image(systemName: "speaker.wave.2")
                                .foregroundStyle(Color.secondary)
                        case .loading:
                            ProgressView().controlSize(.mini)
                        case .playing:
                            Image(systemName: "stop.circle.fill")
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(readAloudPhase == .playing ? "停止朗读" : readAloudPhase == .loading ? "正在准备朗读" : "朗读回复")
                .accessibilityIdentifier("readAloudButton")
            }
            Button {
                MobileHaptics.selection()
                rate(.positive)
            } label: {
                ZStack {
                    if feedbackBusy && pendingRating == .positive { ProgressView().controlSize(.mini) }
                    else {
                        Image(systemName: rating == .positive ? "hand.thumbsup.fill" : "hand.thumbsup")
                            .foregroundStyle(rating == .positive ? Color.accentColor : Color.secondary)
                    }
                }
                .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(rating == .positive ? "撤回赞" : "赞这条回复")
            .disabled(!feedbackEnabled || feedbackBusy)
            Button {
                MobileHaptics.selection()
                rate(.negative)
            } label: {
                ZStack {
                    if feedbackBusy && pendingRating == .negative { ProgressView().controlSize(.mini) }
                    else {
                        Image(systemName: rating == .negative ? "hand.thumbsdown.fill" : "hand.thumbsdown")
                            .foregroundStyle(rating == .negative ? Color.orange : Color.secondary)
                    }
                }
                .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(rating == .negative ? "撤回踩" : "踩这条回复")
            .disabled(!feedbackEnabled || feedbackBusy)
            Menu {
                Button {
                    MobileHaptics.selection()
                    fork()
                } label: {
                    Label("从这条回复分支新对话", systemImage: "arrow.triangle.branch")
                }
            } label: {
                Group {
                    if forkBusy { ProgressView().controlSize(.mini) }
                    else { Image(systemName: "arrow.triangle.branch") }
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("分支新对话")
            .disabled(!forkEnabled || forkBusy)
        }
        .padding(.leading, -12)
        .font(.footnote)
        .foregroundStyle(.secondary)
        .buttonStyle(.plain)
    }

    @ViewBuilder private var timeLabel: some View {
        if let timestamp, timestamp.isFinite {
            let date = Date(timeIntervalSince1970: timestamp / 1000)
            Text(formattedTimestamp(date))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .accessibilityLabel(date.formatted(date: .complete, time: .shortened))
                .accessibilityIdentifier("replyTimestamp")
        }
    }

    private func formattedTimestamp(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if let weekAgo = calendar.date(byAdding: .day, value: -6, to: .now), date >= weekAgo {
            return date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
        }
        return date.formatted(.dateTime.month(.defaultDigits).day().hour().minute())
    }
}
