import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

/// Keeps selected bytes local until Send and retains them after a failed submission.
@MainActor
final class MobileComposerAdditions: ObservableObject {
    @Published var attachments: [MobileDraftAttachment] = []
    /// Cached small thumbnails keyed by draft attachment id so typing never decodes JPEG on the main thread.
    @Published private(set) var thumbnails: [UUID: UIImage] = [:]
    @Published var mode: MobileComposerMode = .message
    @Published var showingMenu = false
    @Published var error: String?
    @Published var importing = false
    private var importGeneration = UUID()
    private var nextPhotoIndex = 1
    var hasAttachments: Bool { !attachments.isEmpty }
    var imageCount: Int { attachments.filter(\.image).count }
    var totalImageBytes: Int { attachments.filter(\.image).reduce(0) { $0 + $1.data.count } }

    /// Removes attachments confirmed delivered and drops their cached thumbnails.
    /// - Parameter ids: delivered attachment identities.
    func removeDelivered(_ ids: Set<UUID>) {
        attachments.removeAll { ids.contains($0.id) }
        for id in ids { thumbnails.removeValue(forKey: id) }
    }

    /// Removes one pending attachment and its cached thumbnail.
    /// - Parameter id: attachment identity to remove.
    func remove(_ id: UUID) {
        removeDelivered([id])
    }

    init() {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--dsh-mobile-test-attachments") {
            attachments = [MobileDraftAttachment(name: "fixture.txt", data: Data("isolated fixture".utf8), image: false)]
            if ProcessInfo.processInfo.arguments.contains("--dsh-mobile-test-many-attachments") {
                attachments += (1...8).map {
                    MobileDraftAttachment(name: "很长的附件名称-\($0)-reference-notes.txt", data: Data([1]), image: false)
                }
            }
        }
        #endif
    }

    /// Restores saved attachment identities and rebuilds their small previews.
    func restoreAttachments(_ stored: [MobileDraftAttachment]) {
        attachments = stored
        thumbnails = [:]
        for item in stored where item.image {
            if let thumbnail = MobileImageThumbnail.make(from: item.data, maxDimension: 96) {
                thumbnails[item.id] = UIImage(cgImage: thumbnail)
            }
        }
    }

    /// Normalizes one camera photo asynchronously so large images never block the main thread or exceed Host limits.
    /// - Parameters:
    ///   - image: captured camera image.
    ///   - limits: Host `imageLimits` projection.
    func addImage(_ image: UIImage, limits: MobileImageLimits = .fallback) async {
        let generation = UUID()
        importGeneration = generation
        importing = true
        error = nil
        defer { if importGeneration == generation { importing = false } }
        guard let raw = image.jpegData(compressionQuality: 0.92) else {
            error = MobileImageNormalizationError.unreadable.localizedDescription
            return
        }
        let suggested = nextPhotoName()
        do {
            let normalized = try await Task.detached(priority: .userInitiated) {
                try MobileImageNormalizer.normalize(data: raw, name: suggested, limits: limits)
            }.value
            guard importGeneration == generation else { return }
            try MobileImageNormalizer.validateAddition(existingCount: imageCount,
                                                       existingBytes: totalImageBytes,
                                                       incomingBytes: normalized.data.count,
                                                       limits: limits)
            let attachment = MobileDraftAttachment(name: normalized.name, data: normalized.data, image: true)
            if let cg = MobileImageThumbnail.make(from: normalized.data, maxDimension: 96) {
                thumbnails[attachment.id] = UIImage(cgImage: cg)
            }
            attachments.append(attachment)
            MobileHaptics.impact(.light)
        } catch {
            if importGeneration == generation {
                self.error = error.localizedDescription
            }
        }
    }

    /// Normalizes and appends one or more photos picked from the system Photos library.
    /// - Parameters:
    ///   - items: selected Photos picker items.
    ///   - limits: Host `imageLimits` projection.
    func loadPhotos(_ items: [PhotosPickerItem], limits: MobileImageLimits = .fallback) async {
        guard !items.isEmpty else { return }
        let generation = UUID()
        importGeneration = generation
        importing = true
        error = nil
        defer { if importGeneration == generation { importing = false } }
        var firstError: String?
        var addedAny = false
        for item in items {
            guard importGeneration == generation else { return }
            do {
                guard let raw = try await item.loadTransferable(type: Data.self) else {
                    throw MobileImageNormalizationError.unreadable
                }
                let suggested = nextPhotoName()
                let normalized = try await Task.detached(priority: .userInitiated) {
                    try MobileImageNormalizer.normalize(data: raw, name: suggested, limits: limits)
                }.value
                guard importGeneration == generation else { return }
                try MobileImageNormalizer.validateAddition(existingCount: imageCount,
                                                           existingBytes: totalImageBytes,
                                                           incomingBytes: normalized.data.count,
                                                           limits: limits)
                let attachment = MobileDraftAttachment(name: normalized.name, data: normalized.data, image: true)
                if let cg = MobileImageThumbnail.make(from: normalized.data, maxDimension: 96) {
                    thumbnails[attachment.id] = UIImage(cgImage: cg)
                }
                attachments.append(attachment)
                addedAny = true
            } catch {
                if firstError == nil { firstError = error.localizedDescription }
            }
        }
        if importGeneration == generation {
            if addedAny { MobileHaptics.impact(.light) }
            if let firstError { self.error = firstError }
        }
    }

    private func nextPhotoName() -> String {
        let index = nextPhotoIndex
        nextPhotoIndex += 1
        return index == 1 && !attachments.contains(where: { $0.name == "照片.jpg" })
            ? "照片.jpg" : "照片-\(index).jpg"
    }

    func loadFiles(_ urls: [URL]) async {
        guard !urls.isEmpty else { return }
        let generation = UUID()
        importGeneration = generation
        importing = true
        error = nil
        defer { if importGeneration == generation { importing = false } }
        do {
            let files = try await Task.detached {
                try urls.map { url in
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    return MobileDraftAttachment(name: url.lastPathComponent,
                                                 data: try Data(contentsOf: url), image: false)
                }
            }.value
            guard importGeneration == generation else { return }
            attachments.append(contentsOf: files)
            if !files.isEmpty { MobileHaptics.impact(.light) }
        } catch {
            if importGeneration == generation {
                self.error = "无法读取所选文件，请重新选择"
            }
        }
    }
}

private struct MobileAddAnchor: PreferenceKey {
    static var defaultValue: Anchor<CGRect>?
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = nextValue() ?? value }
}

struct MobileComposerAddButton: View {
    @ObservedObject var additions: MobileComposerAdditions
    let prepare: () -> Void
    var body: some View {
        Button {
            prepare()
            MobileHaptics.selection()
            withAnimation(.snappy(duration: 0.2)) {
                additions.showingMenu.toggle()
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 19, weight: .medium))
                .rotationEffect(.degrees(additions.showingMenu ? 45 : 0))
                .foregroundStyle(.primary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("添加到对话")
        .accessibilityIdentifier("composerAdd")
        .accessibilityValue(additions.showingMenu ? "已展开" : "已收起")
        .anchorPreference(key: MobileAddAnchor.self, value: .bounds) { $0 }
    }
}

struct MobileComposerAttachmentStrip: View {
    @ObservedObject var additions: MobileComposerAdditions
    @State private var previewAttachment: MobileDraftAttachment?
    @State private var previewImage: UIImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if additions.importing {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.mini)
                    Text("正在处理附件…").font(.caption).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color(uiColor: .secondarySystemBackground), in: Capsule())
                .transition(.opacity)
            }
            if let error = additions.error {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                    Text(error).font(.caption).foregroundStyle(.red)
                    Spacer(minLength: 4)
                    Button {
                        withAnimation(.snappy(duration: 0.18)) { additions.error = nil }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭附件错误提示")
                }
                .padding(.leading, 12)
                .padding(.trailing, 2)
                .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .transition(.opacity)
            }
            if additions.mode != .message {
                HStack(spacing: 8) {
                    Image(systemName: additions.mode == .plan ? "list.bullet" : "target")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(additions.mode == .plan ? Color.accentColor : Color.green)
                    Text(additions.mode.title)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                    Spacer()
                    Button("取消模式") {
                        withAnimation(.snappy(duration: 0.18)) { additions.mode = .message }
                        MobileHaptics.selection()
                    }
                    .font(.caption.weight(.medium))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background((additions.mode == .plan ? Color.accentColor : Color.green).opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .transition(.opacity)
            }
            if !additions.attachments.isEmpty {
                if additions.imageCount >= 2 {
                    Text("已选 \(additions.imageCount) 张照片 · \(MobileAttachmentFormat.byteText(additions.totalImageBytes))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(additions.attachments) { attachment in
                            HStack(spacing: 0) {
                                Button {
                                    guard attachment.image else { return }
                                    previewImage = UIImage(data: attachment.data) ?? additions.thumbnails[attachment.id]
                                    previewAttachment = attachment
                                } label: {
                                    HStack(spacing: 8) {
                                        if attachment.image, let preview = additions.thumbnails[attachment.id] {
                                            Image(uiImage: preview)
                                                .resizable()
                                                .scaledToFill()
                                                .frame(width: 36, height: 36)
                                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                        } else {
                                            Image(systemName: attachment.image ? "photo" : MobileFileBrowser.symbol(for: attachment.name))
                                                .font(.subheadline)
                                                .foregroundStyle(Color.accentColor)
                                                .frame(width: 28, height: 28)
                                        }
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(attachment.name).font(.caption.weight(.medium)).foregroundStyle(.primary)
                                                .lineLimit(1).truncationMode(.middle)
                                            Text(MobileAttachmentFormat.byteText(attachment.data.count))
                                                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                                        }
                                    }
                                    .padding(.leading, 8)
                                    .padding(.vertical, 5)
                                    .frame(minHeight: 46)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(attachment.image ? "预览\(attachment.name)" : attachment.name)
                                Button {
                                    withAnimation(.snappy(duration: 0.18)) { additions.remove(attachment.id) }
                                    MobileHaptics.selection()
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 44, height: 44)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("移除\(attachment.name)")
                            }
                            .frame(maxWidth: 248)
                            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
                            )
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .animation(.snappy(duration: 0.2), value: additions.attachments.count)
        .animation(.snappy(duration: 0.2), value: additions.mode)
        .fullScreenCover(item: $previewAttachment) { attachment in
            NavigationStack {
                ZStack {
                    Color.black.ignoresSafeArea()
                    if let uiImage = previewImage {
                        Image(uiImage: uiImage)
                            .resizable()
                            .scaledToFit()
                            .padding()
                    }
                }
                .navigationTitle(attachment.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") {
                            previewAttachment = nil
                            previewImage = nil
                        }
                    }
                }
            }
            .preferredColorScheme(.dark)
        }
    }
}

private enum MobileAddAction: String, CaseIterable, Identifiable {
    case camera, photos, files, plugins, plan, goal
    var id: String { rawValue }
    var title: String {
        switch self {
        case .camera: "相机"
        case .photos: "照片"
        case .files: "文件"
        case .plugins: "插件"
        case .plan: "方案模式"
        case .goal: "追求目标"
        }
    }
    var symbol: String {
        switch self {
        case .camera: "camera.fill"
        case .photos: "photo.on.rectangle.angled"
        case .files: "paperclip"
        case .plugins: "puzzlepiece.extension.fill"
        case .plan: "list.bullet"
        case .goal: "target"
        }
    }
    var tint: Color {
        switch self {
        case .camera: .blue
        case .photos: .purple
        case .files: .orange
        case .plugins: .teal
        case .plan: .indigo
        case .goal: .green
        }
    }
}

private struct MobileComposerActions: ViewModifier {
    @ObservedObject var additions: MobileComposerAdditions
    let computer: SavedComputer
    var planActive: Bool
    var imageLimits: MobileImageLimits
    var allowPlanAndGoal: Bool
    var onPlanOff: (() -> Void)?
    var onPluginsChanged: (() -> Void)?
    @State private var showingCamera = false
    @State private var showingPhotos = false
    @State private var showingFiles = false
    @State private var showingPlugins = false
    @State private var photos: [PhotosPickerItem] = []
    @Environment(\.sizeCategory) private var sizeCategory

    private var visibleActions: [MobileAddAction] {
        allowPlanAndGoal ? MobileAddAction.allCases : [.camera, .photos, .files, .plugins]
    }

    private var remainingPhotoSlots: Int {
        max(1, min(10, imageLimits.maxImagesPerMessage - additions.imageCount))
    }

    func body(content: Content) -> some View {
        content
            .overlayPreferenceValue(MobileAddAnchor.self) { anchor in
                GeometryReader { geometry in
                    if additions.showingMenu, let anchor {
                        let button = geometry[anchor]
                        let width = min(CGFloat(280), geometry.size.width - 32)
                        let available = max(CGFloat(44), button.minY - 16)
                        let baseHeight: CGFloat = allowPlanAndGoal
                            ? (sizeCategory.isAccessibilityCategory ? 450 : 332)
                            : (sizeCategory.isAccessibilityCategory ? 320 : 232)
                        let menuHeight = min(available, baseHeight)
                        ZStack(alignment: .topLeading) {
                            Color.black.opacity(0.10)
                                .ignoresSafeArea()
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    withAnimation(.snappy(duration: 0.2)) { additions.showingMenu = false }
                                }
                                .accessibilityLabel("收起添加菜单")
                                .accessibilityAddTraits(.isButton)
                                .accessibilityIdentifier("composerMenuDismiss")
                            ScrollView {
                                VStack(spacing: 0) {
                                    ForEach(visibleActions) { action in
                                        if action == .plugins {
                                            Divider().padding(.horizontal, 16).padding(.vertical, 4)
                                        }
                                        Button { select(action) } label: {
                                            HStack(spacing: 12) {
                                                Image(systemName: action.symbol)
                                                    .font(.system(size: 14, weight: .semibold))
                                                    .foregroundStyle(action.tint)
                                                    .frame(width: 30, height: 30)
                                                    .background(action.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                                Text(action.title)
                                                Spacer(minLength: 0)
                                                if (action == .plan && (additions.mode == .plan || planActive))
                                                    || (action == .goal && additions.mode == .goal) {
                                                    Image(systemName: "checkmark")
                                                        .font(.footnote.weight(.semibold))
                                                        .foregroundStyle(Color.accentColor)
                                                }
                                            }
                                            .font(.body)
                                            .foregroundStyle(.primary)
                                            .padding(.horizontal, 14)
                                            .frame(minHeight: 48)
                                            .padding(.vertical, sizeCategory.isAccessibilityCategory ? 6 : 0)
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(MobilePressedButtonStyle(pressedScale: 0.99))
                                        .accessibilityIdentifier("composerAction-\(action.rawValue)")
                                    }
                                }
                                .padding(.vertical, 8)
                            }
                            .frame(width: width, height: menuHeight)
                            .mobileGlass(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                            .shadow(color: .black.opacity(0.14), radius: 18, y: 8)
                            .offset(x: max(16, min(button.minX, geometry.size.width - width - 16)),
                                    y: max(8, button.minY - menuHeight - 8))
                            .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .bottomLeading)))
                            .accessibilityIdentifier("composerQuickMenu")
                        }
                    }
                }
                .animation(.snappy(duration: 0.2), value: additions.showingMenu)
            }
            .photosPicker(isPresented: $showingPhotos, selection: $photos,
                          maxSelectionCount: remainingPhotoSlots, matching: .images)
            .onChange(of: photos) { items in
                guard !items.isEmpty else { return }
                let selected = items
                photos = []
                Task { await additions.loadPhotos(selected, limits: imageLimits) }
            }
            .fullScreenCover(isPresented: $showingCamera) {
                MobileComposerCamera { image in
                    showingCamera = false
                    Task { await additions.addImage(image, limits: imageLimits) }
                }
                .ignoresSafeArea()
            }
            .fileImporter(isPresented: $showingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls): Task { await additions.loadFiles(urls) }
                case .failure:
                    additions.error = "无法打开文件，请重试"
                    MobileHaptics.notify(.error)
                }
            }
            .sheet(isPresented: $showingPlugins) {
                MobileComposerPlugins(computer: computer, onPluginsChanged: onPluginsChanged)
            }
    }

    private func select(_ action: MobileAddAction) {
        MobileHaptics.selection()
        additions.showingMenu = false
        additions.error = nil
        switch action {
        case .camera:
            if additions.imageCount >= imageLimits.maxImagesPerMessage {
                additions.error = "每条消息最多附加 \(imageLimits.maxImagesPerMessage) 张图片"
                MobileHaptics.notify(.warning)
            } else if UIImagePickerController.isSourceTypeAvailable(.camera) {
                showingCamera = true
            } else {
                additions.error = "此设备无法使用相机，请选择照片"
            }
        case .photos:
            if additions.imageCount >= imageLimits.maxImagesPerMessage {
                additions.error = "每条消息最多附加 \(imageLimits.maxImagesPerMessage) 张图片"
                MobileHaptics.notify(.warning)
            } else {
                showingPhotos = true
            }
        case .files: showingFiles = true
        case .plugins: showingPlugins = true
        case .plan:
            if planActive, let onPlanOff { onPlanOff() }
            else { additions.mode = additions.mode == .plan ? .message : .plan }
        case .goal: additions.mode = additions.mode == .goal ? .message : .goal
        }
    }
}

extension View {
    func mobileComposerActions(_ additions: MobileComposerAdditions, computer: SavedComputer,
                               planActive: Bool = false, imageLimits: MobileImageLimits = .fallback,
                               allowPlanAndGoal: Bool = true,
                               onPluginsChanged: (() -> Void)? = nil,
                               onPlanOff: (() -> Void)? = nil) -> some View {
        modifier(MobileComposerActions(additions: additions, computer: computer,
                                       planActive: planActive, imageLimits: imageLimits,
                                       allowPlanAndGoal: allowPlanAndGoal,
                                       onPlanOff: onPlanOff,
                                       onPluginsChanged: onPluginsChanged))
    }
}

private struct MobileComposerCamera: UIViewControllerRepresentable {
    let onImage: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }
    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: MobileComposerCamera
        init(parent: MobileComposerCamera) { self.parent = parent }
        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage { parent.onImage(image) }
            else { parent.dismiss() }
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
    }
}

private struct MobilePluginBundle: Decodable, Identifiable {
    let name: String
    let enabled: Bool
    let optional: Bool
    let installed: Bool
    let availability: String
    let readOnlyReason: String?
    let description: String?
    var id: String { name }
}

/// Bundle changes are explicit, confirmed profile-wide actions, with saved/runtime outcomes kept separate.
private struct MobileComposerPlugins: View {
    private enum PluginNoticeTone {
        case success
        case warning
        case failure

        var symbol: String {
            switch self {
            case .success: return "checkmark.circle.fill"
            case .warning: return "exclamationmark.triangle.fill"
            case .failure: return "xmark.circle.fill"
            }
        }

        var tint: Color {
            switch self {
            case .success: return .green
            case .warning: return .orange
            case .failure: return .red
            }
        }
    }

    let computer: SavedComputer
    var onPluginsChanged: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var bundles: [MobilePluginBundle] = []
    @State private var search = ""
    @State private var loading = false
    @State private var changing = false
    @State private var changingBundleName: String?
    @State private var installingImBundle = false
    @State private var confirmingImInstall = false
    @State private var error: String?
    @State private var notice: String?
    @State private var noticeTone: PluginNoticeTone = .success
    @State private var pending: MobilePluginBundle?

    private var filteredBundles: [MobilePluginBundle] {
        let needle = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return bundles }
        return bundles.filter { bundle in
            let meta = MobilePluginCatalog.presentation(for: bundle.name, rawDescription: bundle.description)
            return bundle.name.localizedCaseInsensitiveContains(needle)
                || meta.title.localizedCaseInsensitiveContains(needle)
                || meta.summary.localizedCaseInsensitiveContains(needle)
                || (bundle.description?.localizedCaseInsensitiveContains(needle) ?? false)
        }
    }

    private func bundles(in category: MobilePluginCatalog.Category) -> [MobilePluginBundle] {
        filteredBundles.filter {
            MobilePluginCatalog.presentation(for: $0.name, rawDescription: $0.description).category == category
        }
    }

    private var offersImInstall: Bool {
        let needle = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard needle.isEmpty, error == nil, !loading else { return false }
        return MobilePluginCatalog.shouldOfferImInstall(installedNames: Set(bundles.map(\.name)))
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label("插件作用于 \(computer.name) 上的整个配置，影响所有对话", systemImage: "info.circle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if loading && bundles.isEmpty { ProgressView("正在读取插件…") }
                if let error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                        Button("重试") { Task { await load() } }
                    }
                }
                if let notice {
                    Section {
                        HStack(spacing: 8) {
                            Label(notice, systemImage: noticeTone.symbol)
                                .foregroundStyle(noticeTone.tint)
                            Spacer(minLength: 4)
                            Button {
                                self.notice = nil
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 36, height: 36)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("关闭通知")
                        }
                    }
                }
                ForEach(MobilePluginCatalog.Category.allCases, id: \.rawValue) { category in
                    let items = bundles(in: category)
                    if !items.isEmpty {
                        Section(category.title) {
                            ForEach(items) { bundle in
                                pluginRow(bundle)
                            }
                        }
                    }
                }
                if offersImInstall {
                    let meta = MobilePluginCatalog.presentation(for: MobilePluginCatalog.imBundleName)
                    Section("按需安装 · IM 机器人") {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                Image(systemName: meta.symbol)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                                    .frame(width: 28, height: 28)
                                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(meta.title).font(.subheadline.weight(.semibold))
                                        Text("实验")
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.orange)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(Color.orange.opacity(0.12), in: Capsule())
                                    }
                                    Text(MobilePluginCatalog.imBundleName)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                            Text(meta.summary).font(.caption).foregroundStyle(.secondary)
                            if let hint = meta.configHint {
                                Text(hint)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .padding(8)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color(uiColor: .secondarySystemBackground),
                                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            HStack {
                                Spacer()
                                Button {
                                    confirmingImInstall = true
                                } label: {
                                    if installingImBundle {
                                        HStack(spacing: 6) {
                                            ProgressView().controlSize(.mini)
                                            Text("正在安装…")
                                        }
                                        .frame(minWidth: 88, minHeight: 28)
                                    } else {
                                        Text("安装并启用")
                                            .frame(minWidth: 88, minHeight: 28)
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(changing || loading || installingImBundle)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                if !loading && filteredBundles.isEmpty && !offersImInstall && error == nil {
                    Text(bundles.isEmpty ? "此电脑暂无可管理的插件" : "没有匹配的插件")
                        .foregroundStyle(.secondary)
                }
            }
            .refreshable { await load() }
            .searchable(text: $search, prompt: "搜索插件（如 语音、朗读、IM）")
            .navigationTitle("插件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    if changing || installingImBundle {
                        ProgressView()
                    } else {
                        Button("完成") { dismiss() }
                    }
                }
            }
            .task { await load() }
            .alert("更改电脑插件", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } })) {
                Button("取消", role: .cancel) { pending = nil }
                Button("确认") {
                    if let bundle = pending { pending = nil; Task { await change(bundle) } }
                }
            } message: {
                let title = pending.map { MobilePluginCatalog.presentation(for: $0.name, rawDescription: $0.description).title } ?? "此插件"
                Text("将在 \(computer.name) 上\(pending?.enabled == true ? "停用" : "启用")「\(title)」，影响该电脑的所有对话，可能需要重启后生效")
            }
            .alert("安装 IM 机器人插件", isPresented: $confirmingImInstall) {
                Button("取消", role: .cancel) {}
                Button("安装") {
                    Task { await installImBundle() }
                }
            } message: {
                Text("将在 \(computer.name) 上安装 \(MobilePluginCatalog.imBundleName)（飞书 / QQ 机器人接入）。安装完成后需按提示在电脑端配置机器人凭证。")
            }
            .interactiveDismissDisabled(changing || installingImBundle)
        }
    }

    private func pluginRow(_ bundle: MobilePluginBundle) -> some View {
        let meta = MobilePluginCatalog.presentation(for: bundle.name, rawDescription: bundle.description)
        let isChangingThis = changing && changingBundleName == bundle.name
        let canToggle = bundle.readOnlyReason == nil && (bundle.availability != "missing" && (bundle.installed || bundle.optional))
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: meta.symbol)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(bundle.enabled ? Color.accentColor : Color.secondary)
                    .frame(width: 28, height: 28)
                    .background((bundle.enabled ? Color.accentColor : Color.secondary).opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(meta.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(2)
                        if meta.experimental {
                            Text("实验")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.orange.opacity(0.12), in: Capsule())
                        }
                    }
                    Text(bundle.name)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                Text(bundle.enabled ? "已启用" : "未启用")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(bundle.enabled ? Color.green : Color.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background((bundle.enabled ? Color.green : Color.secondary).opacity(0.12), in: Capsule())
            }
            if !meta.summary.isEmpty {
                Text(meta.summary).font(.caption).foregroundStyle(.secondary)
            }
            if let hint = meta.configHint {
                Text(hint)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(uiColor: .secondarySystemBackground),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            if canToggle || (bundle.readOnlyReason?.isEmpty == false) || bundle.availability == "missing" {
                HStack {
                    if let reason = bundle.readOnlyReason, !reason.isEmpty {
                        Text(reason).font(.caption2).foregroundStyle(.secondary)
                    } else if bundle.availability == "missing" {
                        Text("电脑端未安装此插件").font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if canToggle {
                        Button {
                            pending = bundle
                        } label: {
                            if isChangingThis {
                                ProgressView().controlSize(.mini).frame(minWidth: 44, minHeight: 28)
                            } else {
                                Text(bundle.enabled ? "停用" : "启用")
                                    .frame(minWidth: 44, minHeight: 28)
                            }
                        }
                        .buttonStyle(.bordered)
                        .disabled(changing || loading || installingImBundle)
                    }
                }
                .font(.subheadline)
            }
        }
        .padding(.vertical, 4)
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let transport = try await MobileComposerTransport.open(computer: computer)
            defer { transport.session.invalidateAndCancel() }
            let value = try await transport.call("pluginManager/listBundles", args: [:])
            bundles = try JSONDecoder().decode([MobilePluginBundle].self, from: JSONSerialization.data(withJSONObject: value))
            error = nil
        } catch { self.error = "无法读取插件，此电脑可能不支持插件管理，请重试" }
    }

    private func installImBundle() async {
        installingImBundle = true
        error = nil
        notice = nil
        defer { installingImBundle = false }
        do {
            let transport = try await MobileComposerTransport.open(computer: computer)
            defer { transport.session.invalidateAndCancel() }
            let value = try await transport.installBundle(spec: MobilePluginCatalog.imBundleName)
            applyNotice(for: value, installed: true)
            await load()
            onPluginsChanged?()
        } catch {
            await load()
            self.error = "IM 插件安装未完成：\(error.localizedDescription)"
            MobileHaptics.notify(.error)
        }
    }

    private func change(_ bundle: MobilePluginBundle) async {
        changing = true
        changingBundleName = bundle.name
        error = nil
        notice = nil
        defer {
            changing = false
            changingBundleName = nil
        }
        do {
            let transport = try await MobileComposerTransport.open(computer: computer)
            defer { transport.session.invalidateAndCancel() }
            guard let value = try await transport.call("pluginManager/setBundleEnabled", args: ["name": bundle.name, "enabled": !bundle.enabled]) as? [String: Any] else {
                throw MobileComposerFailure.unavailable
            }
            applyNotice(for: value, installed: false)
            await load()
            onPluginsChanged?()
        } catch {
            await load()
            self.error = "更改结果尚未确认，已重新读取插件列表，请核对电脑端状态后再操作"
            MobileHaptics.notify(.error)
        }
    }

    private func applyNotice(for value: [String: Any], installed: Bool) {
        switch value["application"] as? String {
        case "applied":
            noticeTone = .success
            notice = installed ? "IM 插件已安装并生效，请按提示配置飞书 / QQ 凭证" : "插件设置已生效"
            MobileHaptics.notify(.success)
        case "restart-required":
            noticeTone = .warning
            notice = installed ? "IM 插件已安装，需要在电脑上重启后生效" : "插件设置已保存，需要在电脑上重启后生效"
            MobileHaptics.notify(.warning)
        case "overridden":
            noticeTone = .warning
            notice = "设置已保存，但被更高优先级的配置覆盖"
            MobileHaptics.notify(.warning)
        default:
            noticeTone = .failure
            notice = installed ? "IM 插件未成功生效，请检查电脑端日志与网络" : "插件未成功生效，请检查电脑端状态后再操作"
            MobileHaptics.notify(.error)
        }
    }
}

extension MobileComposerTransport {
    static func open(computer: SavedComputer) async throws -> MobileComposerTransport {
        guard let origin = URL(string: computer.origin), let pairing = URL(string: computer.connectionURL) else {
            throw MobileComposerFailure.unavailable
        }
        let configuration = URLSessionConfiguration.default
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let cookies = await withCheckedContinuation { continuation in
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { continuation.resume(returning: $0) }
        }
        for cookie in cookies where cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == origin.host {
            configuration.httpCookieStorage?.setCookie(cookie)
        }
        let session = URLSession(configuration: configuration)
        do {
            let (_, response) = try await session.data(from: pairing)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw MobileComposerFailure.unavailable }
            return MobileComposerTransport(session: session, origin: origin)
        } catch {
            session.invalidateAndCancel()
            throw error
        }
    }

}


/// Keeps an unresolved send visible until the original request is confirmed or the user closes it.
struct MobilePendingSubmissionNotice: View {
    let submission: MobilePendingSubmission
    let canReplay: Bool
    let connected: Bool
    let onRetry: () -> Void
    let onForget: () -> Void
    @State private var confirmingForget = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(submission.awaitingReceipt ? "原消息送达待确认" : "新对话创建待确认")
                .font(.footnote.weight(.semibold))
            Text(canReplay
                 ? (connected ? "重试会使用原消息与附件。" : "连接电脑后可重试原消息。")
                 : "请先在电脑上核对原操作是否已执行。")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                if canReplay {
                    Button(action: onRetry) {
                        Text("重试原消息").frame(minWidth: 44, minHeight: 44)
                    }
                        .disabled(!connected)
                        .accessibilityIdentifier("retryOriginalMessage")
                }
                Button { confirmingForget = true } label: {
                    Text("停止跟踪").frame(minWidth: 44, minHeight: 44)
                }
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.borderless)
            .controlSize(.regular)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
        .confirmationDialog("停止跟踪原消息？", isPresented: $confirmingForget, titleVisibility: .visible) {
            Button("停止跟踪", role: .destructive, action: onForget)
            Button("取消", role: .cancel) {}
        } message: {
            Text("原操作可能已执行。当前草稿会保留，再次发送前请核对电脑上的结果。")
        }
    }
}
