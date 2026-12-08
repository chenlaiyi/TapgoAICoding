import SwiftUI

/// Shows the prompts waiting behind the running turn and lets the user edit, remove, or steer them.
struct MobileQueueStrip: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let items: [MobileQueuedItem]
    let running: Bool
    let busyItemID: String?
    let error: String?
    let onEdit: (MobileQueuedItem) -> Void
    let onRemove: (MobileQueuedItem) -> Void
    let onSteer: (MobileQueuedItem) -> Void

    @State private var expanded = false

    var body: some View {
        Group {
            if !items.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    header
                    if expanded {
                        if items.count > 2 {
                            ScrollView {
                                VStack(spacing: 8) {
                                    ForEach(items) { item in row(item) }
                                }
                            }
                            .frame(height: 220)
                        } else {
                            VStack(spacing: 8) {
                                ForEach(items) { item in row(item) }
                            }
                        }
                    }
                    if let error {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                            Text(error).font(.caption).foregroundStyle(.orange)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .mobileGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
        .onChange(of: items.isEmpty) { empty in
            if empty { expanded = false }
        }
    }

    private var header: some View {
        Button {
            withAnimation(.snappy(duration: 0.2)) { expanded.toggle() }
            MobileHaptics.selection()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "text.line.first.and.arrowtriangle.forward")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(items.count) 条排队消息")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.primary)
                    if !expanded, let first = items.first {
                        Text(first.preview).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(expanded ? 0 : -90))
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("queueStripHeader")
        .accessibilityValue(expanded ? "已展开" : "已收起")
    }

    private func row(_ item: MobileQueuedItem) -> some View {
        let isBusy = busyItemID == item.id
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                Text(item.text.isEmpty ? "附件" : item.text)
                    .font(.caption)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if isBusy {
                    ProgressView().controlSize(.mini)
                } else if item.isSteering {
                    Text("插话中")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                        .fixedSize()
                }
                if !item.attachments.isEmpty {
                    Label("\(item.attachments.count)", systemImage: "paperclip")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
            }
            if !item.attachments.isEmpty {
                Text("含附件的排队消息请在电脑上编辑")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 4) { rowActionButtons(item) }
                } else {
                    HStack(spacing: 12) {
                        rowActionButtons(item)
                    }
                }
            }
            .font(.caption.weight(.medium))
            .buttonStyle(.borderless)
        }
        .padding(10)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func rowActionButtons(_ item: MobileQueuedItem) -> some View {
        if running {
            Button(item.isSteering ? "插话中" : "插话发送") {
                MobileHaptics.selection()
                onSteer(item)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .disabled(busyItemID != nil || item.isSteering)
            .accessibilityLabel(item.isSteering ? "已在插话发送中" : "立即插话发送")
            .accessibilityIdentifier("queueSteer-\(item.id)")
        }
        Button("编辑") {
            MobileHaptics.selection()
            onEdit(item)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .disabled(busyItemID != nil || !item.isEditable)
        .accessibilityLabel("编辑排队消息")
        .accessibilityIdentifier("queueEdit-\(item.id)")
        if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
        Button("删除", role: .destructive) {
            MobileHaptics.selection()
            onRemove(item)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .disabled(busyItemID != nil)
        .accessibilityLabel("删除排队消息")
        .accessibilityIdentifier("queueRemove-\(item.id)")
    }
}
