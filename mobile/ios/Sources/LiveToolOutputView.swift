import SwiftUI

/// A bounded log viewport follows new output only until the reader scrolls or pauses it.
struct LiveToolOutputView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let output: MobileToolOutput
    @State private var following = true
    @State private var wrapLines = true
    @State private var copied = false
    private let tail = "live-output-tail"

    private var statusColor: Color {
        switch output.phase {
        case .streaming: return .green
        case .connecting: return .accentColor
        case .disconnected, .unavailable: return .orange
        case .failed: return .red
        case .completed, .stopped: return .secondary.opacity(0.6)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) { statusText; actionBar }
            } else {
                HStack(spacing: 8) { statusText; Spacer(minLength: 4); actionBar }
            }
            if output.gap {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    Text("部分较早输出已省略或未能恢复，最终返回以工具结果为准")
                        .font(.caption)
                        .foregroundStyle(.primary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            ScrollViewReader { reader in
                VStack(alignment: .leading, spacing: 4) {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 4) { followCaption; followButton(reader) }
                    } else {
                        HStack { followCaption; Spacer(minLength: 4); followButton(reader) }
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            if wrapLines {
                                Text(output.text.isEmpty ? "等待新输出…" : output.text)
                                    .font(.system(.caption, design: .monospaced))
                                    .lineSpacing(2.5)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .accessibilityIdentifier("liveToolOutputText")
                            } else {
                                ScrollView(.horizontal, showsIndicators: true) {
                                    Text(output.text.isEmpty ? "等待新输出…" : output.text)
                                        .font(.system(.caption, design: .monospaced))
                                        .lineSpacing(2.5)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .accessibilityIdentifier("liveToolOutputText")
                                }
                            }
                            Color.clear.frame(height: 1).id(tail)
                        }
                        .padding(12)
                    }
                    .frame(height: 210)
                    .background(Color(uiColor: .tertiarySystemBackground),
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
                    )
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 12).onChanged { gesture in
                            if gesture.translation.height > 12 && abs(gesture.translation.height) > abs(gesture.translation.width) {
                                following = false
                            }
                        }
                    )
                    .onAppear { reader.scrollTo(tail, anchor: .bottom) }
                    .onChange(of: output.revision) { _ in
                        if following { reader.scrollTo(tail, anchor: .bottom) }
                    }
                }
            }
        }
        .accessibilityIdentifier("liveToolOutput")
    }

    private var statusText: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
            Text(output.status).font(.caption.weight(.medium)).foregroundStyle(.secondary)
        }
    }

    private var actionBar: some View {
        HStack(spacing: 4) {
            Button {
                wrapLines.toggle()
                MobileHaptics.selection()
            } label: {
                Image(systemName: wrapLines ? "text.alignleft" : "arrow.left.and.right")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(wrapLines ? Color.accentColor : Color.secondary)
                    .frame(width: 36, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(wrapLines ? "切换为横向滚动" : "切换为自动换行")
            copyButton
        }
    }

    private var copyButton: some View {
        Button(copied ? "已复制" : "复制预览") {
            UIPasteboard.general.string = output.text
            MobileHaptics.impact(.light)
            copied = true
        }
        .font(.caption).frame(minHeight: 44).disabled(output.text.isEmpty)
        .foregroundStyle(copied ? Color.green : Color.accentColor)
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .milliseconds(1500))
            if !Task.isCancelled { copied = false }
        }
    }

    private var followCaption: some View {
        Text(output.phase == .disconnected ? "连接已中断，等待重连"
             : !output.active ? "查看已收到的输出"
             : following ? "正在跟随最新输出" : "已暂停跟随，输出仍在接收")
            .font(.caption2).foregroundStyle(.secondary)
    }

    private func followButton(_ reader: ScrollViewProxy) -> some View {
        let pause = output.phase == .streaming && following
        return Button(!output.active ? "回到末尾" : pause ? "暂停跟随" : "回到最新") {
            MobileHaptics.selection()
            following = !pause
            if !pause { reader.scrollTo(tail, anchor: .bottom) }
        }
        .font(.caption.weight(.medium)).frame(minHeight: 44)
    }
}

#if DEBUG
private struct ToolOutputFixtureAction: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    var advanceToolOutputFixture: (() -> Void)? {
        get { self[ToolOutputFixtureAction.self] }
        set { self[ToolOutputFixtureAction.self] = newValue }
    }
}
#endif
