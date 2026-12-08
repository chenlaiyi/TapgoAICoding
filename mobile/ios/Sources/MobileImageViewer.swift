import SwiftUI
import UIKit

/// Full-screen viewer for one or more durable transcript images: swipe gallery, pinch/double-tap zoom,
/// swipe-down dismissal, save to Photos, and share the original file.
struct MobileImageViewer: View {
    let references: [MobileImageRef]
    let initialIndex: Int
    let thumbnail: (MobileImageRef) -> UIImage?
    /// Reads the original bytes from the Host.
    let loader: (MobileImageRef) async -> Data?

    @Environment(\.dismiss) private var dismiss
    @State private var currentIndex: Int
    @State private var images: [String: UIImage] = [:]
    @State private var loadingFull: Set<String> = []
    @State private var failedIDs: Set<String> = []
    @State private var shareURLs: [String: URL] = [:]
    @State private var showingChrome = true
    @State private var savedIDs: Set<String> = []
    @State private var fullLoadFailedIDs: Set<String> = []
    @State private var savingPhoto = false
    @State private var message: String?
    @State private var saver: MobilePhotoSaver?
    @State private var dragDismissY: CGFloat = 0
    @State private var currentPageZoomed = false

    init(references: [MobileImageRef], initialIndex: Int = 0,
         thumbnail: @escaping (MobileImageRef) -> UIImage?,
         loader: @escaping (MobileImageRef) async -> Data?) {
        self.references = references
        let clamped = references.isEmpty ? 0 : min(max(0, initialIndex), references.count - 1)
        self.initialIndex = clamped
        self.thumbnail = thumbnail
        self.loader = loader
        _currentIndex = State(initialValue: clamped)
    }

    init(reference: MobileImageRef, thumbnail: UIImage?, loader: @escaping () async -> Data?) {
        self.init(references: [reference], initialIndex: 0,
                  thumbnail: { _ in thumbnail }, loader: { _ in await loader() })
    }

    private var currentReference: MobileImageRef? {
        references.indices.contains(currentIndex) ? references[currentIndex] : nil
    }

    private var currentImage: UIImage? {
        guard let ref = currentReference else { return nil }
        return images[ref.attachmentID] ?? thumbnail(ref)
    }

    var body: some View {
        ZStack {
            Color.black
                .opacity(max(0.2, 1.0 - abs(dragDismissY) / 360.0))
                .ignoresSafeArea()
            if references.count > 1 {
                TabView(selection: $currentIndex) {
                    ForEach(Array(references.enumerated()), id: \.offset) { index, ref in
                        MobileZoomableImagePage(
                            reference: ref,
                            image: images[ref.attachmentID] ?? thumbnail(ref),
                            failed: failedIDs.contains(ref.attachmentID),
                            isActivePage: currentIndex == index,
                            onRetry: { Task { await load(ref) } },
                            onSingleTap: { withAnimation(.easeInOut(duration: 0.18)) { showingChrome.toggle() } },
                            onZoomChanged: { zoomed in
                                if currentIndex == index { currentPageZoomed = zoomed }
                            },
                            onSwipeDownChanged: { dragDismissY = $0 },
                            onSwipeDownDismiss: { dismiss() }
                        )
                        .tag(index)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .offset(y: dragDismissY)
            } else if let ref = currentReference {
                MobileZoomableImagePage(
                    reference: ref,
                    image: images[ref.attachmentID] ?? thumbnail(ref),
                    failed: failedIDs.contains(ref.attachmentID),
                    isActivePage: true,
                    onRetry: { Task { await load(ref) } },
                    onSingleTap: { withAnimation(.easeInOut(duration: 0.18)) { showingChrome.toggle() } },
                    onZoomChanged: { currentPageZoomed = $0 },
                    onSwipeDownChanged: { dragDismissY = $0 },
                    onSwipeDownDismiss: { dismiss() }
                )
                .offset(y: dragDismissY)
            }
        }
        .preferredColorScheme(.dark)
        .overlay(alignment: .top) {
            if showingChrome { toolbar.transition(.opacity) }
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: 8) {
                messageLabel
                if let ref = currentReference, fullLoadFailedIDs.contains(ref.attachmentID),
                   !failedIDs.contains(ref.attachmentID) {
                    HStack(spacing: 8) {
                        Text("原图加载失败，当前为缩略图")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.9))
                        Button("重试原图") {
                            Task { await load(ref) }
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.yellow)
                        .frame(minHeight: 36)
                    }
                    .padding(.horizontal, 12)
                    .background(Color.black.opacity(0.65), in: Capsule())
                }
                if showingChrome, let ref = currentReference { caption(for: ref) }
            }
        }
        .task(id: currentIndex) {
            dragDismissY = 0
            currentPageZoomed = false
            if let ref = currentReference { await load(ref) }
        }
        .onDisappear { cleanupShareFiles() }
        .accessibilityIdentifier("imageViewer")
    }

    private var toolbar: some View {
        HStack(spacing: 6) {
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.system(size: 16, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .mobileGlass(in: Circle(), interactive: true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭")
            Spacer(minLength: 8)
            if references.count > 1 {
                Text("\(currentIndex + 1) / \(references.count)")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .mobileGlass(in: Capsule())
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                if let ref = currentReference, let shareURL = shareURLs[ref.attachmentID] {
                    ShareLink(item: shareURL) {
                        Image(systemName: "square.and.arrow.up").font(.system(size: 16, weight: .semibold))
                            .frame(width: 44, height: 44)
                            .mobileGlass(in: Circle(), interactive: true)
                    }
                    .accessibilityLabel("分享图片")
                } else {
                    Color.clear.frame(width: 44, height: 44)
                }
                Button { save() } label: {
                    let isSaved = currentReference.map { savedIDs.contains($0.attachmentID) } ?? false
                    Group {
                        if savingPhoto {
                            ProgressView().controlSize(.mini).tint(.white)
                        } else {
                            Image(systemName: isSaved ? "checkmark" : "square.and.arrow.down")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(isSaved ? Color.green : Color.white)
                        }
                    }
                    .frame(width: 44, height: 44)
                    .mobileGlass(in: Circle(), interactive: true)
                }
                .buttonStyle(.plain)
                .disabled(currentImage == nil || savingPhoto)
                .accessibilityLabel(currentReference.map { savedIDs.contains($0.attachmentID) } == true ? "已存储到相册" : "存储图片")
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 16)
        .background(
            LinearGradient(colors: [Color.black.opacity(0.65), .clear], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .top)
        )
    }

    private func caption(for ref: MobileImageRef) -> some View {
        var meta: [String] = []
        if ref.width > 0, ref.height > 0 { meta.append("\(ref.width)×\(ref.height)") }
        if ref.bytes > 0 { meta.append(MobileAttachmentFormat.byteText(ref.bytes)) }
        return HStack(spacing: 8) {
            Text(ref.name ?? "图片")
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
            if !meta.isEmpty {
                Text(meta.joined(separator: " · "))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.75))
            }
            if loadingFull.contains(ref.attachmentID) {
                ProgressView().controlSize(.mini).tint(.white)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .mobileGlass(in: Capsule())
        .padding(.bottom, 22)
    }

    @ViewBuilder
    private var messageLabel: some View {
        if let message {
            Text(message)
                .font(.caption.weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .mobileGlass(in: Capsule())
                .task(id: message) {
                    try? await Task.sleep(for: .seconds(2))
                    if !Task.isCancelled {
                        withAnimation(.easeOut(duration: 0.2)) { self.message = nil }
                    }
                }
        }
    }

    private func load(_ ref: MobileImageRef) async {
        let id = ref.attachmentID
        if images[id] != nil && shareURLs[id] != nil { return }
        failedIDs.remove(id)
        fullLoadFailedIDs.remove(id)
        loadingFull.insert(id)
        defer { loadingFull.remove(id) }
        guard let data = await loader(ref) else {
            fullLoadFailedIDs.insert(id)
            if images[id] == nil && thumbnail(ref) == nil { failedIDs.insert(id) }
            return
        }
        if let decoded = UIImage(data: data) { images[id] = decoded }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TapgoShare", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let url = try? MobileImageExport.write(data: data, name: ref.name,
                                                  mediaType: ref.mediaType, in: directory) {
            shareURLs[id] = url
        }
    }

    private func cleanupShareFiles() {
        let urls = Array(shareURLs.values)
        shareURLs = [:]
        guard !urls.isEmpty else { return }
        Task {
            try? await Task.sleep(for: .seconds(2))
            for url in urls {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private func save() {
        guard let ref = currentReference, !savingPhoto else { return }
        savingPhoto = true
        Task {
            if images[ref.attachmentID] == nil {
                await load(ref)
            }
            guard let image = images[ref.attachmentID] ?? thumbnail(ref) else {
                savingPhoto = false
                message = "原图尚未就绪，请稍后重试"
                MobileHaptics.notify(.error)
                return
            }
            let saver = MobilePhotoSaver { success in
                self.saver = nil
                self.savingPhoto = false
                if success {
                    savedIDs.insert(ref.attachmentID)
                    MobileHaptics.notify(.success)
                } else {
                    MobileHaptics.notify(.error)
                }
                message = success ? "已存储到相册" : "无法存储，请在系统设置中允许访问相册"
            }
            self.saver = saver
            saver.save(image)
        }
    }
}

/// One zoomable image page inside `MobileImageViewer`.
private struct MobileZoomableImagePage: View {
    let reference: MobileImageRef
    let image: UIImage?
    let failed: Bool
    let isActivePage: Bool
    let onRetry: () -> Void
    let onSingleTap: () -> Void
    let onZoomChanged: (Bool) -> Void
    let onSwipeDownChanged: (CGFloat) -> Void
    let onSwipeDownDismiss: () -> Void

    @State private var scale: CGFloat = 1
    @State private var committedScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var committedOffset: CGSize = .zero
    @State private var pendingSingleTap: Task<Void, Never>?

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.clear
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(scale)
                        .offset(offset)
                        .accessibilityLabel(reference.name ?? "图片")
                } else if failed {
                    VStack(spacing: 12) {
                        Image(systemName: "photo.badge.exclamationmark")
                            .font(.largeTitle)
                            .foregroundStyle(.white.opacity(0.65))
                        Text("图片加载失败").font(.subheadline).foregroundStyle(.white)
                        Button("重试", action: onRetry)
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    ProgressView().tint(.white)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .contentShape(Rectangle())
            .gesture(
                MagnificationGesture()
                    .onChanged { value in
                        let nextScale = min(4.5, max(1, committedScale * value))
                        scale = nextScale
                        offset = clampedOffset(committedOffset, for: nextScale, in: geometry.size)
                        onZoomChanged(nextScale > 1.01)
                    }
                    .onEnded { _ in
                        committedScale = scale
                        if scale <= 1.01 {
                            withAnimation(.easeOut(duration: 0.16)) { resetZoom() }
                        } else {
                            committedOffset = clampedOffset(offset, for: scale, in: geometry.size)
                            offset = committedOffset
                        }
                    }
            )
            .gesture(
                scale > 1.01
                    ? DragGesture(minimumDistance: 4)
                        .onChanged { value in
                            let raw = CGSize(width: committedOffset.width + value.translation.width,
                                             height: committedOffset.height + value.translation.height)
                            offset = clampedOffset(raw, for: scale, in: geometry.size)
                        }
                        .onEnded { _ in
                            committedOffset = offset
                        }
                    : nil
            )
            .simultaneousGesture(
                scale <= 1.01
                    ? DragGesture(minimumDistance: 12)
                        .onChanged { value in
                            if value.translation.height > 12,
                               abs(value.translation.height) > abs(value.translation.width) * 1.2 {
                                onSwipeDownChanged(value.translation.height)
                            } else {
                                onSwipeDownChanged(0)
                            }
                        }
                        .onEnded { value in
                            if value.translation.height > 110,
                               abs(value.translation.height) > abs(value.translation.width) * 1.2 {
                                onSwipeDownDismiss()
                            } else {
                                withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) {
                                    onSwipeDownChanged(0)
                                }
                            }
                        }
                    : nil
            )
            .onTapGesture(count: 2) {
                pendingSingleTap?.cancel()
                pendingSingleTap = nil
                guard image != nil else { return }
                withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) {
                    if scale > 1.01 {
                        resetZoom()
                    } else {
                        scale = 2.5
                        committedScale = 2.5
                        onZoomChanged(true)
                    }
                }
            }
            .onTapGesture(count: 1) {
                pendingSingleTap?.cancel()
                pendingSingleTap = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(220))
                    guard !Task.isCancelled else { return }
                    onSingleTap()
                }
            }
            .onChange(of: isActivePage) { active in
                if !active && scale > 1.01 {
                    resetZoom()
                }
            }
        }
    }

    private func clampedOffset(_ proposed: CGSize, for scale: CGFloat, in container: CGSize) -> CGSize {
        guard scale > 1.01 else { return .zero }
        let maxX = container.width * (scale - 1) * 0.5
        let maxY = container.height * (scale - 1) * 0.5
        return CGSize(
            width: min(maxX, max(-maxX, proposed.width)),
            height: min(maxY, max(-maxY, proposed.height))
        )
    }

    private func resetZoom() {
        scale = 1
        committedScale = 1
        offset = .zero
        committedOffset = .zero
        onZoomChanged(false)
    }
}

/// Serializes the write into the photo library, which reports its outcome through an ObjC selector.
private final class MobilePhotoSaver: NSObject {
    private var completion: ((Bool) -> Void)?

    init(completion: @escaping (Bool) -> Void) {
        self.completion = completion
    }

    func save(_ image: UIImage) {
        UIImageWriteToSavedPhotosAlbum(image, self, #selector(image(_:didFinishSavingWithError:contextInfo:)), nil)
    }

    @objc private func image(_ image: UIImage, didFinishSavingWithError error: NSError?,
                             contextInfo: UnsafeRawPointer?) {
        let completion = completion
        self.completion = nil
        completion?(error == nil)
    }
}
