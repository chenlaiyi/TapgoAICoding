import SwiftUI

/// Lists files a turn delivered or linked, each opening the shared Quick Look preview.
struct MobileDeliverablesView: View {
    let files: [MobileDeliverable]
    let loadFile: (String) async throws -> MobileWorkspaceFile
    @State private var preview: MobileDeliverableTarget?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("交付文件 \(files.count)")
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 6)
            ForEach(Array(files.enumerated()), id: \.element.id) { index, file in
                if index > 0 { Divider().padding(.leading, 44) }
                Button {
                    MobileHaptics.selection()
                    preview = MobileDeliverableTarget(path: file.path)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: file.isImage ? "photo" : MobileFileBrowser.symbol(for: file.name))
                            .font(.subheadline)
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 24, height: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(file.name)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if !file.subtitle.isEmpty {
                                Text(file.subtitle)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .frame(minHeight: 46)
                    .contentShape(Rectangle())
                }
                .buttonStyle(MobilePressedButtonStyle(pressedScale: 0.99))
                .contextMenu {
                    Button {
                        preview = MobileDeliverableTarget(path: file.path)
                    } label: {
                        Label("预览文件", systemImage: "doc.text.magnifyingglass")
                    }
                    Button {
                        UIPasteboard.general.string = file.path
                        MobileHaptics.impact(.light)
                    } label: {
                        Label("复制路径", systemImage: "doc.on.doc")
                    }
                }
                .accessibilityLabel("预览 \(file.name)")
            }
        }
        .padding(.bottom, 4)
        .background(Color(uiColor: .secondarySystemBackground),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
        .sheet(item: $preview) { target in
            MobileFilePreviewSheet(path: target.path) { try await loadFile(target.path) }
        }
    }
}

/// One pending file preview.
private struct MobileDeliverableTarget: Identifiable {
    let id = UUID()
    let path: String
}
