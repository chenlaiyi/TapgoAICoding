import SwiftUI
import UIKit

/// Workspace directory browser: folders push deeper, files open the existing preview sheet.
struct MobileFileBrowserView: View {
    let loadDirectory: (String) async throws -> MobileDirectoryListing
    let loadFile: (String) async throws -> MobileWorkspaceFile
    @Environment(\.dismiss) private var dismiss
    @State private var pathStack: [MobileBrowserRoute] = []

    var body: some View {
        NavigationStack(path: $pathStack) {
            MobileDirectoryView(path: "", loadDirectory: loadDirectory, loadFile: loadFile,
                                navigateTo: navigate(to:), onClose: { dismiss() })
                .navigationDestination(for: MobileBrowserRoute.self) { route in
                    MobileDirectoryView(path: route.path, loadDirectory: loadDirectory, loadFile: loadFile,
                                        navigateTo: navigate(to:), onClose: { dismiss() })
                }
        }
    }

    private func navigate(to targetPath: String) {
        if targetPath.isEmpty {
            pathStack.removeAll()
            return
        }
        let segments = MobileFileBrowser.breadcrumbs(for: targetPath).dropFirst()
        pathStack = segments.map { MobileBrowserRoute(path: $0.path) }
    }
}

private struct MobileBrowserRoute: Hashable {
    let path: String
}

private struct MobileBrowserPreview: Identifiable {
    let id = UUID()
    let path: String
}

private struct MobileDirectoryView: View {
    let path: String
    let loadDirectory: (String) async throws -> MobileDirectoryListing
    let loadFile: (String) async throws -> MobileWorkspaceFile
    let navigateTo: (String) -> Void
    let onClose: () -> Void
    @State private var listing: MobileDirectoryListing?
    @State private var error: String?
    @State private var loading = true
    @State private var revision = 0
    @State private var preview: MobileBrowserPreview?
    @State private var search = ""
    @State private var toast: String?

    private var directoryTitle: String {
        guard !path.isEmpty else { return "文件" }
        let name = URL(fileURLWithPath: path).lastPathComponent
        return name.isEmpty ? "文件" : name
    }

    var body: some View {
        VStack(spacing: 0) {
            if !path.isEmpty {
                breadcrumbBar
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(Color(uiColor: .secondarySystemGroupedBackground))
                Divider()
            }
            Group {
                if loading && listing == nil {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("正在读取目录…").font(.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let error, listing == nil {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.title2).foregroundStyle(.orange)
                        Text(error).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        Button("重试") { revision += 1 }
                            .buttonStyle(.borderedProminent)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let listing {
                    List {
                        if let error {
                            Section {
                                Label(error, systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption).foregroundStyle(.orange)
                            }
                        }
                        if listing.entries.isEmpty {
                            VStack(spacing: 8) {
                                Image(systemName: "folder").font(.title2).foregroundStyle(.tertiary)
                                Text("空目录").font(.subheadline).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 28)
                            .listRowBackground(Color.clear)
                        } else if filteredEntries.isEmpty {
                            VStack(spacing: 8) {
                                Image(systemName: "magnifyingglass").font(.title2).foregroundStyle(.tertiary)
                                Text("没有匹配的文件").font(.subheadline).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 28)
                            .listRowBackground(Color.clear)
                        }
                        ForEach(MobileFileBrowser.sorted(filteredEntries)) { entry in
                            let entryPath = MobileFileBrowser.child(entry.name, of: path)
                            if entry.isDirectory {
                                NavigationLink(value: MobileBrowserRoute(path: entryPath)) {
                                    row(entry, symbol: "folder.fill", tint: .accentColor)
                                }
                                .contextMenu {
                                    Button { copyPath(entryPath) } label: {
                                        Label("复制路径", systemImage: "doc.on.doc")
                                    }
                                }
                                .accessibilityLabel(MobileFileBrowser.accessibilityLabel(for: entry))
                                .accessibilityHint("进入文件夹")
                            } else if entry.isFile {
                                let symbol = MobileFileBrowser.symbol(for: entry.name)
                                Button {
                                    MobileHaptics.selection()
                                    preview = MobileBrowserPreview(path: entryPath)
                                } label: {
                                    row(entry, symbol: symbol, tint: tint(for: symbol))
                                }
                                .foregroundStyle(.primary)
                                .contextMenu {
                                    Button { preview = MobileBrowserPreview(path: entryPath) } label: {
                                        Label("预览文件", systemImage: "doc.text.magnifyingglass")
                                    }
                                    Button { copyPath(entryPath) } label: {
                                        Label("复制路径", systemImage: "doc.on.doc")
                                    }
                                }
                                .accessibilityLabel(MobileFileBrowser.accessibilityLabel(for: entry))
                                .accessibilityHint("打开文件预览")
                            } else {
                                row(entry, symbol: "questionmark.square.dashed", tint: .secondary)
                                    .contextMenu {
                                        Button { copyPath(entryPath) } label: {
                                            Label("复制路径", systemImage: "doc.on.doc")
                                        }
                                    }
                                    .accessibilityLabel(MobileFileBrowser.accessibilityLabel(for: entry))
                            }
                        }
                        if listing.truncated {
                            Text("目录项过多，Host 仅返回前 \(listing.entries.count) 项")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .refreshable { await load() }
                }
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .mobileToast($toast, topPadding: 12)
        .navigationTitle(directoryTitle)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, prompt: "筛选当前目录")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成", action: onClose).accessibilityLabel("关闭文件浏览")
            }
        }
        .task(id: revision) { await load() }
        .sheet(item: $preview) { request in
            MobileFilePreviewSheet(path: request.path) { try await loadFile(request.path) }
        }
    }

    private var breadcrumbBar: some View {
        let crumbs = MobileFileBrowser.breadcrumbs(for: path)
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Array(crumbs.enumerated()), id: \.offset) { index, crumb in
                        let isLast = index == crumbs.count - 1
                        Button {
                            if !isLast {
                                MobileHaptics.selection()
                                navigateTo(crumb.path)
                            }
                        } label: {
                            Text(crumb.title)
                                .font(.caption.weight(isLast ? .semibold : .regular))
                                .foregroundStyle(isLast ? Color.primary : Color.accentColor)
                                .padding(.horizontal, 10)
                                .frame(minHeight: 32)
                                .background(isLast ? Color(uiColor: .tertiarySystemFill) : Color.clear,
                                            in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(isLast)
                        .id(index)
                        if !isLast {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            }
            .onAppear {
                if !crumbs.isEmpty { proxy.scrollTo(crumbs.count - 1, anchor: .trailing) }
            }
        }
    }

    private func tint(for symbol: String) -> Color {
        switch symbol {
        case "swift": return .orange
        case "chevron.left.forwardslash.chevron.right": return .blue
        case "terminal": return .green
        case "curlybraces": return .purple
        case "doc.plaintext": return .teal
        case "photo": return .pink
        case "doc.richtext": return .red
        default: return .secondary
        }
    }

    private func copyPath(_ value: String) {
        UIPasteboard.general.string = value
        MobileHaptics.impact(.light)
        toast = "已复制路径"
    }

    /// Entries matching the current search text.
    private var filteredEntries: [MobileDirectoryEntry] {
        MobileFileBrowser.filtered(listing?.entries ?? [], search: search)
    }

    private func row(_ entry: MobileDirectoryEntry, symbol: String, tint: Color) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .frame(width: 22)
            Text(entry.name).lineLimit(2)
            Spacer()
            if let size = entry.size {
                Text(MobileFileSize.format(size))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .frame(minHeight: 44)
    }

    private func load() async {
        loading = true
        error = nil
        defer { if !Task.isCancelled { loading = false } }
        do {
            let value = try await loadDirectory(path)
            try Task.checkCancellation()
            listing = value
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}
