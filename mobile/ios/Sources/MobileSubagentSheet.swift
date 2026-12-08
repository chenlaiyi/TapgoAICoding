import SwiftUI
import UIKit

/// Lists every direct child agent recorded in the parent catalog and opens local child sessions natively.
struct MobileSubagentSheet: View {
    let entries: [MobileSubagentEntry]
    let activities: [MobileChatActivity]
    var onOpen: ((MobileSubagentEntry) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var toastMessage: String?

    var body: some View {
        NavigationStack {
            Group {
                if entries.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "person.2")
                            .font(.largeTitle)
                            .foregroundStyle(.tertiary)
                        Text("还没有子智能体")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(entries) { entry in
                            let openable = entry.mode != "external" && onOpen != nil
                            Group {
                                if openable, let onOpen {
                                    Button {
                                        MobileHaptics.selection()
                                        dismiss()
                                        onOpen(entry)
                                    } label: {
                                        rowContent(entry, openable: true)
                                    }
                                    .buttonStyle(.plain)
                                } else {
                                    rowContent(entry, openable: false)
                                }
                            }
                            .contextMenu {
                                if openable, let onOpen {
                                    Button {
                                        MobileHaptics.selection()
                                        dismiss()
                                        onOpen(entry)
                                    } label: {
                                        Label(entry.mode == "continuable" ? "进入子智能体对话" : "查看执行记录",
                                              systemImage: "arrow.up.right.square")
                                    }
                                }
                                Button {
                                    UIPasteboard.general.string = entry.id
                                    MobileHaptics.impact(.light)
                                    toastMessage = "已复制智能体 ID"
                                } label: {
                                    Label("复制智能体 ID", systemImage: "doc.on.doc")
                                }
                            }
                        }
                    }
                }
            }
            .mobileToast($toastMessage, topPadding: 12)
            .navigationTitle("子智能体")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func rowContent(_ entry: MobileSubagentEntry, openable: Bool) -> some View {
        let running = MobileSubagentCatalog.isRunning(entry, activities: activities)
        let failed = MobileSubagentCatalog.hasFailed(entry, activities: activities)
        let modeText = MobileSubagentContext.localizedMode(entry.mode)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(entry.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                HStack(spacing: 4) {
                    if running {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: failed ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                            .font(.caption2)
                    }
                    Text(status(entry)).font(.caption2.weight(.semibold))
                }
                .foregroundStyle(running ? Color.accentColor : (failed ? Color.orange : Color.green))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background((running ? Color.accentColor : (failed ? Color.orange : Color.green)).opacity(0.12),
                            in: Capsule())
            }
            HStack(spacing: 6) {
                Text(modeText)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(entry.mode == "continuable" ? Color.accentColor : Color.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background((entry.mode == "continuable" ? Color.accentColor : Color.secondary).opacity(0.10),
                                in: Capsule())
                Text(entry.id)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if openable {
                    HStack(spacing: 3) {
                        Text(entry.mode == "continuable" ? "可续接对话" : "查看记录")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            if let label = entry.label, label != entry.displayName {
                Text(label).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private func status(_ entry: MobileSubagentEntry) -> String {
        if MobileSubagentCatalog.isRunning(entry, activities: activities) { return "运行中" }
        if MobileSubagentCatalog.hasFailed(entry, activities: activities) { return "运行失败" }
        return "已完成"
    }
}
