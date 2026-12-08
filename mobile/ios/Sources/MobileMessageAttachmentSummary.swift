import SwiftUI
import UIKit

/// Loads and renders transcript thumbnails without exposing the chat view model to this view.
struct MobileAttachmentPreviewSource {
    /// Returns a decoded thumbnail when one is already cached.
    var image: (MobileImageRef) -> UIImage? = { _ in nil }
    /// Whether the last fetch for one image failed.
    var failed: (MobileImageRef) -> Bool = { _ in false }
    /// Starts one fetch for an image that is not cached yet.
    var load: (MobileImageRef) async -> Void = { _ in }
    /// Clears a failed fetch so the tile can try again.
    var retry: (MobileImageRef) -> Void = { _ in }
    /// Last failure reason for the tile, when known.
    var error: (MobileImageRef) -> String? = { _ in nil }
    /// Opens one image in the full-screen viewer.
    var open: (MobileImageRef) -> Void = { _ in }
    /// Opens a swipeable gallery when a message or tool result has multiple images.
    var openGallery: (([MobileImageRef], Int) -> Void)? = nil
}

/// Compact attachment chips: an image thumbnail plus its name, or a file name plus its size.
struct MobileMessageAttachmentSummary: View {
    let attachments: [MobileMessageAttachment]
    var preview = MobileAttachmentPreviewSource()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(attachments.enumerated()), id: \.element.identity) { index, attachment in
                chip(attachment)
                    .accessibilityIdentifier("messageAttachment-\(index)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
    }

    private var accessibilityLabel: String {
        let images = attachments.compactMap(\.image).count
        let files = attachments.compactMap(\.file).count
        return "\(images) 张图片，\(files) 个文件"
    }

    private func openImage(_ reference: MobileImageRef) {
        MobileHaptics.selection()
        let allImages = attachments.compactMap(\.image)
        if let openGallery = preview.openGallery,
           let index = allImages.firstIndex(where: { $0.attachmentID == reference.attachmentID }) {
            openGallery(allImages, index)
        } else {
            preview.open(reference)
        }
    }

    @ViewBuilder
    private func chip(_ attachment: MobileMessageAttachment) -> some View {
        switch attachment {
        case .image(let image):
            let loaded = preview.image(image)
            let failed = preview.failed(image)
            Button {
                if loaded != nil {
                    openImage(image)
                } else if failed {
                    MobileHaptics.selection()
                    preview.retry(image)
                }
            } label: {
                HStack(spacing: 9) {
                    thumbnailView(image, loaded: loaded, failed: failed)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(image.name ?? "图片")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if image.bytes > 0 {
                            Text(MobileAttachmentFormat.byteText(image.bytes))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        if let failure = preview.error(image) {
                            Text(failure).font(.caption2).foregroundStyle(.orange).lineLimit(2)
                        }
                    }
                    .frame(maxWidth: 160, alignment: .leading)
                }
                .padding(6)
                .background(Color(uiColor: .secondarySystemBackground),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.primary.opacity(0.07), lineWidth: 0.5)
                )
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(MobilePressedButtonStyle(pressedScale: 0.99))
            .disabled(loaded == nil && !failed)
            .accessibilityLabel(failed ? "重新加载图片" : "查看\(image.name ?? "图片")")
        case .file(let file):
            HStack(spacing: 8) {
                Image(systemName: MobileFileBrowser.symbol(for: file.name))
                    .font(.subheadline)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 24, height: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(file.name)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if file.bytes > 0 {
                        Text(MobileAttachmentFormat.byteText(file.bytes))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: 190, alignment: .leading)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(uiColor: .secondarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.primary.opacity(0.07), lineWidth: 0.5)
            )
        }
    }

    @ViewBuilder
    private func thumbnailView(_ reference: MobileImageRef, loaded: UIImage?, failed: Bool) -> some View {
        if let image = loaded {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        } else if failed {
            VStack(spacing: 2) {
                Image(systemName: "arrow.clockwise").font(.caption)
                Text("重试").font(.caption2)
            }
            .foregroundStyle(.orange)
            .frame(width: 56, height: 56)
            .background(Color(uiColor: .tertiarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(uiColor: .tertiarySystemBackground))
                ProgressView().controlSize(.mini)
            }
            .frame(width: 56, height: 56)
            .task(id: reference.attachmentID) { await preview.load(reference) }
        }
    }
}
