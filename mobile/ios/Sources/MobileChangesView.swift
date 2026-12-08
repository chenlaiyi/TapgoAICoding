import SwiftUI
import UIKit

/// One listed change with the index its diff endpoint expects.
private struct MobileChangedFile: Identifiable {
    let index: Int
    let file: MobileChangesSummary.File
    var id: Int { index }
}

/// One tapped file awaiting native preview.
private struct MobileFilePreviewRequest: Identifiable {
    let id = UUID()
    let path: String
}

/// A summary chip opens retained, turn-scoped file comparisons without reading current workspace state.
struct MobileChangesView: View {
    let sequence: Int
    let deliverables: [String]
    let loadSummary: (Int) async throws -> MobileChangesSummary
    let loadDiff: (Int, Int) async throws -> MobileFileDiff
    let loadFile: (String) async throws -> MobileWorkspaceFile
    @State private var summary: MobileChangesSummary?
    @State private var error: String?
    @State private var expired = false
    @State private var loading = false
    @State private var showing = false
    @State private var revision = 0
    @State private var previewRequest: MobileFilePreviewRequest?
    @State private var category: MobileChangesCategory = .all
    /// Whether the collapsed chip stretches to the width its container offers.
    var fillWidth = false
    @State private var search = ""

    /// Files surviving the category and path filter, keeping their diff indices.
    private var filteredFiles: [MobileChangedFile] {
        guard let summary else { return [] }
        let presented = Set(deliverables)
        return summary.files.indices.compactMap { index in
            let file = summary.files[index]
            return MobileChangesFilter.fileMatches(file, category: category, search: search,
                                                   deliverables: presented)
                ? MobileChangedFile(index: index, file: file) : nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let summary, summary.total > 0 {
                Button {
                    MobileHaptics.selection()
                    showing = true
                } label: {
                    HStack(spacing: 6) {
                        Text("\(summary.total) 个文件")
                        if summary.added > 0 { Text("+\(summary.added)").foregroundStyle(.green) }
                        if summary.deleted > 0 { Text("−\(summary.deleted)").foregroundStyle(.red) }
                        Spacer(minLength: 2)
                        Image(systemName: "chevron.right").font(.system(size: 9))
                    }
                    .font(.caption.monospacedDigit().weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 38)
                    .frame(maxWidth: fillWidth ? .infinity : nil)
                    .contentShape(Capsule())
                    .mobileGlass(in: Capsule(), interactive: true)
                }
                .buttonStyle(MobilePressedButtonStyle())
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("replyFileChanges")
            } else if let error {
                HStack(spacing: 8) {
                    Text(error).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    if !expired {
                        Button("重试") { revision += 1 }
                            .font(.caption.weight(.medium))
                            .frame(minHeight: 44)
                    }
                }
            } else if loading {
                ProgressView().controlSize(.small).accessibilityLabel("正在读取文件变更")
            }
        }
        .task(id: "\(sequence)-\(revision)") {
            loading = true
            error = nil
            expired = false
            summary = nil
            defer { if !Task.isCancelled { loading = false } }
            do {
                let value = try await loadSummary(sequence)
                try Task.checkCancellation()
                summary = value
            }
            catch {
                if !Task.isCancelled {
                    expired = (error as? MobileReplyFailure) == .expired
                    self.error = error.localizedDescription
                }
            }
        }
        .sheet(isPresented: $showing, onDismiss: {
            category = .all
            search = ""
        }) {
            if let summary {
                NavigationStack {
                    List {
                        Section {
                            if filteredFiles.isEmpty {
                                Text(category == .deliverables && deliverables.isEmpty
                                     ? "本轮没有标记为交付物的文件"
                                     : "没有匹配的文件")
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(filteredFiles) { entry in
                                HStack(spacing: 6) {
                                    NavigationLink {
                                        MobileFileDiffView(file: entry.file,
                                                           load: { try await loadDiff(sequence, entry.index) },
                                                           loadFile: { try await loadFile(entry.file.path) })
                                    } label: {
                                        HStack(spacing: 10) {
                                            Image(systemName: MobileFileBrowser.symbol(for: entry.file.display))
                                                .font(.subheadline)
                                                .foregroundStyle(Color.accentColor)
                                                .frame(width: 24)
                                            VStack(alignment: .leading, spacing: 5) {
                                                Text(entry.file.display).font(.subheadline).lineLimit(3)
                                                HStack(spacing: 10) {
                                                    if entry.file.binary == true { Text("二进制文件") }
                                                    else if entry.file.oversized == true { Text("文件过大，无法预览") }
                                                    else {
                                                        Text("+\(entry.file.added)").foregroundStyle(.green)
                                                        Text("−\(entry.file.deleted)").foregroundStyle(.red)
                                                    }
                                                }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                            }
                                            .padding(.vertical, 4)
                                        }
                                    }
                                    .accessibilityIdentifier("changedFile-\(entry.index)")
                                    Button {
                                        MobileHaptics.selection()
                                        previewRequest = MobileFilePreviewRequest(path: entry.file.path)
                                    } label: {
                                        Image(systemName: "doc.text.magnifyingglass")
                                            .frame(width: 44, height: 44)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.borderless)
                                    .accessibilityLabel("预览 \(entry.file.display)")
                                    .accessibilityIdentifier("previewFile-\(entry.index)")
                                }
                                .contextMenu {
                                    Button {
                                        previewRequest = MobileFilePreviewRequest(path: entry.file.path)
                                    } label: {
                                        Label("预览文件", systemImage: "doc.text.magnifyingglass")
                                    }
                                    Button {
                                        UIPasteboard.general.string = entry.file.path
                                        MobileHaptics.impact(.light)
                                    } label: {
                                        Label("复制路径", systemImage: "doc.on.doc")
                                    }
                                }
                            }
                        } header: {
                            Text("\(summary.total) 个文件 · +\(summary.added) −\(summary.deleted)")
                                .monospacedDigit()
                        } footer: {
                            VStack(alignment: .leading, spacing: 4) {
                                if summary.total > summary.files.count {
                                    Text("仅保留前 \(summary.files.count) 个文件的差异预览，总计包含其余文件")
                                }
                                Text("暂不区分暂存与未暂存状态")
                            }
                        }
                    }
                    .sheet(item: $previewRequest) { request in
                        MobileFilePreviewSheet(path: request.path) { try await loadFile(request.path) }
                    }
                    .navigationTitle("文件变更").navigationBarTitleDisplayMode(.inline)
                    .searchable(text: $search, prompt: "按路径筛选")
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Menu {
                                Picker("筛选", selection: $category) {
                                    ForEach(MobileChangesCategory.allCases) { item in
                                        Text(item.rawValue).tag(item)
                                    }
                                }
                            } label: {
                                Label(category.rawValue, systemImage: "line.3.horizontal.decrease.circle")
                            }
                            .accessibilityLabel("筛选文件，当前\(category.rawValue)")
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { showing = false }.accessibilityLabel("关闭文件变更")
                        }
                    }
                }
                .presentationDetents([.large])
            }
        }
    }
}

private struct MobileFileDiffView: View {
    @Environment(\.colorScheme) private var colorScheme
    let file: MobileChangesSummary.File
    let load: () async throws -> MobileFileDiff
    let loadFile: () async throws -> MobileWorkspaceFile
    @State private var diff: MobileFileDiff?
    @State private var error: String?
    @State private var expired = false
    @State private var revision = 0
    @State private var wrapLines = false
    @State private var copiedPath = false
    @State private var toastMessage: String?
    @State private var showingPreview = false

    private var addedTextColor: Color {
        colorScheme == .dark ? Color(red: 0.45, green: 0.90, blue: 0.56) : Color(red: 0.06, green: 0.39, blue: 0.16)
    }

    private var deletedTextColor: Color {
        colorScheme == .dark ? Color(red: 1.0, green: 0.52, blue: 0.52) : Color(red: 0.64, green: 0.06, blue: 0.15)
    }

    var body: some View {
        Group {
            if let diff {
                if diff.kind == .binary || diff.kind == .oversized {
                    VStack(spacing: 14) {
                        Image(systemName: diff.kind == .binary ? "doc.zipper" : "doc.badge.ellipsis")
                            .font(.system(size: 34))
                            .foregroundStyle(.secondary)
                        Text(diff.kind == .binary ? "二进制文件无法显示文本差异" : "文件过大，未保留文本差异预览")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button {
                            showingPreview = true
                        } label: {
                            Label("预览当前文件", systemImage: "doc.text.magnifyingglass")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(28)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let hunks = diff.hunks {
                    GeometryReader { geometry in
                        ScrollView {
                            if wrapLines {
                                diffContent(diff: diff, hunks: hunks, wrap: true, minWidth: geometry.size.width)
                            } else {
                                ScrollView(.horizontal, showsIndicators: true) {
                                    diffContent(diff: diff, hunks: hunks, wrap: false, minWidth: geometry.size.width)
                                }
                            }
                        }
                        .accessibilityIdentifier("replyFileDiff")
                    }
                }
            } else if let error {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.title2).foregroundStyle(.orange)
                    Text(error).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    if !expired {
                        Button("重试") { revision += 1 }
                            .buttonStyle(.borderedProminent)
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView("正在读取文件差异…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel("正在读取文件差异")
            }
        }
        .mobileToast($toastMessage, topPadding: 12)
        .navigationTitle(file.display).navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { wrapLines.toggle() }
                    MobileHaptics.selection()
                } label: {
                    Image(systemName: wrapLines ? "text.alignleft" : "arrow.left.and.right")
                        .foregroundStyle(wrapLines ? Color.accentColor : Color.primary)
                }
                .accessibilityLabel(wrapLines ? "切换为横向滚动" : "切换为自动换行")
                Button {
                    UIPasteboard.general.string = file.path
                    MobileHaptics.impact(.light)
                    copiedPath = true
                    toastMessage = "已复制路径"
                } label: {
                    Image(systemName: copiedPath ? "checkmark" : "doc.on.doc")
                        .foregroundStyle(copiedPath ? Color.green : Color.primary)
                }
                .accessibilityLabel(copiedPath ? "已复制路径" : "复制文件路径")
                Button { showingPreview = true } label: {
                    Image(systemName: "doc.text.magnifyingglass")
                }
                .accessibilityLabel("预览文件")
            }
        }
        .task(id: copiedPath) {
            guard copiedPath else { return }
            try? await Task.sleep(for: .milliseconds(1500))
            if !Task.isCancelled { copiedPath = false }
        }
        .sheet(isPresented: $showingPreview) {
            MobileFilePreviewSheet(path: file.path, load: loadFile)
        }
        .task(id: revision) {
            error = nil
            expired = false
            do { diff = try await load() }
            catch {
                if !Task.isCancelled {
                    expired = (error as? MobileReplyFailure) == .expired
                    self.error = error.localizedDescription
                }
            }
        }
    }

    private func diffContent(diff: MobileFileDiff, hunks: [MobileFileDiff.Hunk], wrap: Bool,
                             minWidth: CGFloat) -> some View {
        let maxLine = hunks.map { max($0.oldStart + $0.oldLines, $0.newStart + $0.newLines) }.max() ?? 1
        let gutterWidth = MobileDiffLines.gutterWidth(maxLine: maxLine)
        return LazyVStack(alignment: .leading, spacing: 0) {
            if diff.coarse == true {
                Text("本次比较按整文件替换展示").foregroundStyle(.orange).padding(12)
            }
            if diff.before == false { Text("新增文件").foregroundStyle(.secondary).padding(12) }
            else if diff.after == false { Text("已删除文件").foregroundStyle(.secondary).padding(12) }
            if hunks.isEmpty { Text("没有文本行差异").padding() }
            ForEach(Array(hunks.enumerated()), id: \.offset) { _, hunk in
                let rows = MobileDiffLines.rows(oldStart: hunk.oldStart, newStart: hunk.newStart, lines: hunk.lines)
                Text("@@ −\(hunk.oldStart),\(hunk.oldLines) +\(hunk.newStart),\(hunk.newLines) @@")
                    .foregroundStyle(Color.accentColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(Color.accentColor.opacity(0.09))
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    HStack(alignment: .top, spacing: 8) {
                        Text("\(MobileDiffLines.gutterText(row.oldLine, width: gutterWidth)) \(MobileDiffLines.gutterText(row.newLine, width: gutterWidth))")
                            .foregroundStyle(.secondary.opacity(0.75))
                            .fixedSize(horizontal: true, vertical: false)
                            .accessibilityHidden(true)
                        Text(row.text.isEmpty ? " " : row.text)
                            .foregroundStyle(row.kind == .added ? addedTextColor : row.kind == .deleted ? deletedTextColor : Color.primary)
                            .fixedSize(horizontal: !wrap, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 2.5)
                    .background(
                        row.kind == .added ? Color.green.opacity(colorScheme == .dark ? 0.16 : 0.12)
                        : row.kind == .deleted ? Color.red.opacity(colorScheme == .dark ? 0.16 : 0.11)
                        : Color.clear
                    )
                }
            }
        }
        .frame(minWidth: minWidth, alignment: .leading)
        .font(.system(.caption, design: .monospaced))
        .textSelection(.enabled)
    }
}
