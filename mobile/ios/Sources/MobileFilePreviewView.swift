import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// Native Quick Look preview for one workspace file, with share, save, and retry.
struct MobileFilePreviewSheet: View {
    let path: String
    let load: () async throws -> MobileWorkspaceFile
    @Environment(\.dismiss) private var dismiss
    @State private var file: MobileWorkspaceFile?
    @State private var previewURL: URL?
    @State private var error: String?
    @State private var revision = 0
    @State private var previewDirectory: URL?
    @State private var showingExporter = false
    @State private var exportNotice: String?
    @State private var exportError: String?

    private var exportContentType: UTType {
        let ext = URL(fileURLWithPath: title).pathExtension
        if !ext.isEmpty, let type = UTType(filenameExtension: ext) {
            return type
        }
        return .data
    }

    var body: some View {
        NavigationStack {
            Group {
                if let previewURL {
                    QuickLookView(url: previewURL)
                        .ignoresSafeArea(edges: .bottom)
                        .overlay(alignment: .bottom) {
                            if let file {
                                Text(MobileFileSize.format(file.byteCount))
                                    .font(.caption2.monospacedDigit().weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .mobileGlass(in: Capsule())
                                    .padding(.bottom, 12)
                                    .allowsHitTesting(false)
                            }
                        }
                } else if let error {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.largeTitle).foregroundStyle(.orange)
                        Text(error).multilineTextAlignment(.center).foregroundStyle(.secondary)
                        Button("重试") { revision += 1 }
                            .buttonStyle(.borderedProminent)
                    }
                    .padding(24)
                } else {
                    ProgressView("正在读取文件…")
                }
            }
            .mobileToast($exportNotice, topPadding: 12)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                if file != nil, let previewURL {
                    ToolbarItemGroup(placement: .primaryAction) {
                        ShareLink(item: previewURL) {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityLabel("分享文件")
                        Button {
                            MobileHaptics.selection()
                            showingExporter = true
                        } label: {
                            Image(systemName: "folder.badge.plus")
                        }
                        .accessibilityLabel("存储到文件")
                    }
                }
            }
            .alert("无法存储文件", isPresented: Binding(
                get: { exportError != nil },
                set: { if !$0 { exportError = nil } }
            )) {
                Button("好", role: .cancel) { exportError = nil }
            } message: {
                Text(exportError ?? "")
            }
        }
        .task(id: revision) { await loadFile() }
        .fileExporter(isPresented: $showingExporter,
                      document: file.map { MobilePreviewDocument(data: $0.data) },
                      contentType: exportContentType,
                      defaultFilename: MobileFilePreviewName.name(forPath: path)) { result in
            switch result {
            case .success:
                MobileHaptics.notify(.success)
                exportNotice = "已存储到文件"
            case .failure(let failure):
                MobileHaptics.notify(.error)
                exportError = "保存失败：\(failure.localizedDescription)"
            }
        }
        .onDisappear {
            guard let directory = previewDirectory else { return }
            previewDirectory = nil
            // A Files export may still be reading the copy; remove it once that sheet is gone.
            Task {
                try? await Task.sleep(for: .seconds(2))
                try? FileManager.default.removeItem(at: directory)
            }
        }
    }

    private var title: String {
        file?.name ?? MobileFilePreviewName.name(forPath: path)
    }

    private func loadFile() async {
        file = nil
        previewURL = nil
        error = nil
        do {
            let loaded = try await load()
            try Task.checkCancellation()
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("dsh-preview-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            previewDirectory = directory
            let name = loaded.name.isEmpty ? "file" : loaded.name
            let url = directory.appendingPathComponent(name)
            guard FileManager.default.createFile(atPath: url.path, contents: loaded.data) else {
                throw MobileFilePreviewError.writeFailed
            }
            file = loaded
            previewURL = url
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Hosts Quick Look as a SwiftUI view.
private struct QuickLookView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {
        guard context.coordinator.url != url else { return }
        context.coordinator.url = url
        controller.reloadData()
    }

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL

        init(url: URL) { self.url = url }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}

/// Bytes exported through the Files sheet.
private struct MobilePreviewDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.data]

    var data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
