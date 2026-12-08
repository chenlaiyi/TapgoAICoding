import Foundation
import SwiftUI

/// Microphone control before Send, with the same idle and recording states in both composers.
struct MobileVoiceButton: View {
    @ObservedObject var voice: MobileVoiceInput
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: voice.recording ? "stop.fill" : "mic")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(voice.recording ? "停止语音输入" : "语音输入")
    }
}

/// Recording bar: cancel, bounded live waveform, elapsed timer, stop, and send.
struct MobileRecordingBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var voice: MobileVoiceInput
    var canSend = true
    let onCancel: () -> Void
    let onStop: () -> Void
    let onSend: () -> Void

    private var busy: Bool {
        voice.starting || voice.finalizing
    }

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 36, height: 36)
                    .background(Color(uiColor: .secondarySystemBackground), in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("取消语音输入")
            if busy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.mini)
                    Text(voice.finalizing
                         ? (voice.activeIsCloud ? "云端识别中…" : "正在识别…")
                         : "正在启动麦克风…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
            } else {
                TimelineView(.animation(minimumInterval: 0.1)) { context in
                    let pulse = reduceMotion ? 1.0 : (0.45 + 0.55 * abs(sin(context.date.timeIntervalSinceReferenceDate * 3.0)))
                    VStack(spacing: 2) {
                        HStack(spacing: 4) {
                            Image(systemName: voice.activeIsCloud ? "cloud.fill" : "waveform")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(voice.activeIsCloud ? Color.accentColor : Color.secondary)
                            Text(voice.activeSourceLabel)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        HStack(spacing: 8) {
                            Circle()
                                .fill(Color.red.opacity(pulse))
                                .frame(width: 8, height: 8)
                                .accessibilityHidden(true)
                            GeometryReader { geo in
                                let barWidth: CGFloat = 2.5
                                let spacing: CGFloat = 2.5
                                let maxBars = max(6, min(voice.samples.count, Int((geo.size.width + spacing) / (barWidth + spacing))))
                                let visible = voice.samples.suffix(maxBars)
                                HStack(spacing: spacing) {
                                    ForEach(Array(visible.enumerated()), id: \.offset) { _, level in
                                        Capsule()
                                            .fill(level > 0.14 ? Color.accentColor.opacity(0.85) : Color.secondary.opacity(0.38))
                                            .frame(width: barWidth, height: max(4, 4 + level * 20))
                                    }
                                }
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                            }
                            .frame(height: 24)
                            .clipped()
                            if let startedAt = voice.startedAt {
                                let elapsed = max(0, Int(context.date.timeIntervalSince(startedAt)))
                                Text(String(format: "%d:%02d", elapsed / 60, elapsed % 60))
                                    .font(.caption2.monospacedDigit().weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color(uiColor: .secondarySystemBackground), in: Capsule())
                                    .fixedSize()
                            }
                        }
                    }
                }
            }
            Button(action: onStop) {
                Image(systemName: "stop.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.primary)
                    .frame(width: 36, height: 36)
                    .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(busy)
            .accessibilityLabel("停止语音输入")
            Button(action: onSend) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background((busy || !canSend) ? Color(uiColor: .tertiaryLabel) : Color.accentColor, in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(busy || !canSend)
            .accessibilityLabel("发送")
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .mobileGlass(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}
