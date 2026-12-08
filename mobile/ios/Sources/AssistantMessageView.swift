import SwiftUI
import UIKit

private enum MessageBlock {
    case paragraph(String)
    case heading(Int, String)
    case code(String, String)
    case list([MessageListItem])
    case quote(String)
    case rule
    case table([[String]])
}

private struct MessageListItem {
    let depth: Int
    let marker: String
    let text: String
    let checked: Bool?
}

private enum MessageMarkdown {
    static func parse(_ source: String) -> [MessageBlock] {
        let lines = source.components(separatedBy: "\n")
        var blocks: [MessageBlock] = []
        var index = 0
        while index < lines.count {
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            if line.isEmpty { index += 1; continue }
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                let fence = String(line.prefix(3))
                let language = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                index += 1
                var code: [String] = []
                while index < lines.count && !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                    code.append(lines[index])
                    index += 1
                }
                if index < lines.count { index += 1 }
                blocks.append(.code(language, code.joined(separator: "\n")))
                continue
            }
            let hashes = line.prefix(while: { $0 == "#" }).count
            if (1...6).contains(hashes), line.dropFirst(hashes).hasPrefix(" ") {
                blocks.append(.heading(hashes, String(line.dropFirst(hashes + 1))))
                index += 1
                continue
            }
            if line.count >= 3, Set(line.filter { !$0.isWhitespace }).isSubset(of: Set<Character>(["-", "*", "_"])),
               Set(line.filter { !$0.isWhitespace }).count == 1 {
                blocks.append(.rule)
                index += 1
                continue
            }
            if line.hasPrefix(">") {
                var quoted: [String] = []
                while index < lines.count {
                    let current = lines[index].trimmingCharacters(in: .whitespaces)
                    guard current.hasPrefix(">") else { break }
                    quoted.append(String(current.dropFirst()).trimmingCharacters(in: .whitespaces))
                    index += 1
                }
                blocks.append(.quote(quoted.joined(separator: "\n")))
                continue
            }
            if let first = listItem(lines[index]) {
                var items = [first]
                index += 1
                while index < lines.count, let next = listItem(lines[index]) {
                    items.append(next)
                    index += 1
                }
                blocks.append(.list(items))
                continue
            }
            if index + 1 < lines.count, line.contains("|"), isTableDivider(lines[index + 1]) {
                var rows = [tableCells(line)]
                index += 2
                while index < lines.count, lines[index].contains("|"),
                      !lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                    rows.append(tableCells(lines[index]))
                    index += 1
                }
                blocks.append(.table(rows))
                continue
            }
            var paragraph = [lines[index]]
            index += 1
            while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).isEmpty,
                  !startsBlock(lines[index]) {
                paragraph.append(lines[index])
                index += 1
            }
            blocks.append(.paragraph(softWrapped(paragraph)))
        }
        return blocks
    }

    private static func startsBlock(_ source: String) -> Bool {
        let line = source.trimmingCharacters(in: .whitespaces)
        let hashes = line.prefix(while: { $0 == "#" }).count
        let nonSpace = line.filter { !$0.isWhitespace }
        let isRule = line.count >= 3
            && Set(nonSpace).isSubset(of: Set<Character>(["-", "*", "_"]))
            && Set(nonSpace).count == 1
        return line.hasPrefix("```") || line.hasPrefix("~~~") || line.hasPrefix(">")
            || isRule
            || ((1...6).contains(hashes) && line.dropFirst(hashes).hasPrefix(" "))
            || listItem(line) != nil
    }

    private static func listItem(_ source: String) -> MessageListItem? {
        let indent = source.prefix(while: { $0 == " " || $0 == "\t" })
            .reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
        let line = source.trimmingCharacters(in: .whitespaces)
        var marker: String
        var content: String
        if let bullet = ["- ", "* ", "+ "].first(where: { line.hasPrefix($0) }) {
            marker = "•"
            content = String(line.dropFirst(bullet.count))
        } else {
            guard let dot = line.firstIndex(of: "."), dot != line.startIndex,
                  line[line.startIndex..<dot].allSatisfy(\.isNumber),
                  line[line.index(after: dot)...].hasPrefix(" ") else { return nil }
            marker = String(line[...dot])
            content = String(line[line.index(dot, offsetBy: 2)...])
        }
        let checked: Bool?
        if content.hasPrefix("[ ] ") {
            checked = false
            content = String(content.dropFirst(4))
        } else if content.hasPrefix("[x] ") || content.hasPrefix("[X] ") {
            checked = true
            content = String(content.dropFirst(4))
        } else {
            checked = nil
        }
        return MessageListItem(depth: min(indent / 2, 4), marker: marker,
                               text: content, checked: checked)
    }

    private static func softWrapped(_ lines: [String]) -> String {
        guard let first = lines.first else { return "" }
        return lines.dropFirst().reduce(first.trimmingCharacters(in: .whitespaces)) { result, line in
            let hardBreak = result.hasSuffix("  ") || result.hasSuffix("\\")
            let separator = hardBreak ? "\n" : " "
            return result.trimmingCharacters(in: .whitespaces) + separator
                + line.trimmingCharacters(in: .whitespaces)
        }
    }

    private static func isTableDivider(_ source: String) -> Bool {
        let cells = tableCells(source)
        return !cells.isEmpty && cells.allSatisfy { cell in
            let marks = cell.filter { !$0.isWhitespace }
            return marks.filter { $0 == "-" }.count >= 3
                && marks.allSatisfy { $0 == "-" || $0 == ":" }
        }
    }

    private static func tableCells(_ source: String) -> [String] {
        var line = source.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("|") { line.removeFirst() }
        if line.hasSuffix("|") { line.removeLast() }
        return line.split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }
}

struct AssistantMessageView: View {
    let text: String
    let reasoning: String?
    var showCopy = true
    /// Whether a code block at this Markdown block index was left expanded.
    var expandedCodeBlocks: (Int) -> Bool = { _ in false }
    /// Records a code block's expand or collapse.
    var onCodeExpansionChange: ((Int, Bool) -> Void)?

    @ScaledMetric(relativeTo: .body) private var bodySize: CGFloat = 15
    @ScaledMetric(relativeTo: .title2) private var h1Size: CGFloat = 19
    @ScaledMetric(relativeTo: .title3) private var h2Size: CGFloat = 17
    @ScaledMetric(relativeTo: .headline) private var h3Size: CGFloat = 15.5
    @ScaledMetric(relativeTo: .footnote) private var tableSize: CGFloat = 13
    @State private var reasoningExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let reasoning, !reasoning.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    Button {
                        withAnimation(.snappy(duration: 0.22)) { reasoningExpanded.toggle() }
                        MobileHaptics.selection()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "sparkles")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                                .accessibilityHidden(true)
                            Text("思考过程")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.down")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .rotationEffect(.degrees(reasoningExpanded ? 0 : -90))
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(reasoningExpanded ? "已展开" : "已收起")
                    if reasoningExpanded {
                        Divider().padding(.horizontal, 12)
                        markdown(reasoning)
                            .foregroundStyle(.secondary)
                            .padding(12)
                            .transition(.opacity)
                    }
                }
                .background(Color(uiColor: .secondarySystemBackground).opacity(0.75),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
                )
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            markdown(text)
            if showCopy && !text.isEmpty {
                AssistantCopyButton(text: text, label: "复制", accessibilityLabel: "复制回复")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func markdown(_ source: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(MessageMarkdown.parse(source).enumerated()), id: \.offset) { index, block in
                blockView(block, index: index)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
        .tint(.accentColor)
    }

    @ViewBuilder
    private func blockView(_ block: MessageBlock, index: Int) -> some View {
        switch block {
        case .paragraph(let value):
            inline(value)
                .font(.system(size: bodySize))
                .lineSpacing(4.5)
                .foregroundStyle(Color.primary.opacity(0.92))
        case .heading(let level, let value):
            inline(value)
                .font(.system(size: level == 1 ? h1Size : level == 2 ? h2Size : h3Size, weight: .semibold))
                .foregroundStyle(.primary)
                .lineSpacing(3)
                .padding(.top, index == 0 ? 0 : 8)
        case .code(let language, let value):
            AssistantCodeBlock(language: language, value: value,
                               initialExpanded: expandedCodeBlocks(index),
                               onExpandedChange: onCodeExpansionChange.map { callback in
                                   { expanded in callback(index, expanded) }
                               })
        case .list(let items):
            let markerWidth = max(20, items.map {
                ceil(($0.marker as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: bodySize)]).width)
            }.max() ?? 20)
            VStack(alignment: .leading, spacing: 7) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if let checked = item.checked {
                            Image(systemName: checked ? "checkmark.square.fill" : "square")
                                .foregroundStyle(checked ? Color.accentColor : Color.secondary)
                                .frame(width: markerWidth)
                        } else {
                            Text(item.marker)
                                .foregroundStyle(.secondary)
                                .frame(width: markerWidth, alignment: .trailing)
                        }
                        inline(item.text)
                            .foregroundStyle(item.checked == true ? Color.secondary : Color.primary.opacity(0.92))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.system(size: bodySize))
                    .lineSpacing(4)
                    .padding(.leading, CGFloat(item.depth) * 14)
                }
            }
        case .quote(let value):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.accentColor.opacity(0.55))
                    .frame(width: 3)
                inline(value)
                    .font(.system(size: max(13.5, bodySize - 0.5)))
                    .foregroundStyle(.secondary)
                    .lineSpacing(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color(uiColor: .secondarySystemBackground).opacity(0.65),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        case .rule:
            Divider().padding(.vertical, 4)
        case .table(let rows):
            if (rows.first?.count ?? 0) <= 3 {
                tableRows(rows, compact: true)
            } else {
                ScrollView(.horizontal, showsIndicators: true) {
                    tableRows(rows, compact: false)
                }
            }
        }
    }

    private func tableRows(_ rows: [[String]], compact: Bool) -> some View {
        let columnCount = rows.map(\.count).max() ?? 0
        return Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
                GridRow {
                    ForEach(0..<columnCount, id: \.self) { colIndex in
                        let cell = colIndex < row.count ? row[colIndex] : ""
                        inline(cell)
                            .font(.system(size: tableSize, weight: rowIndex == 0 ? .semibold : .regular))
                            .foregroundStyle(rowIndex == 0 ? Color.primary : Color.primary.opacity(0.9))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(minWidth: compact ? 0 : 108,
                                   maxWidth: compact ? .infinity : 220,
                                   alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 9)
                    }
                }
                .background(
                    rowIndex == 0
                        ? Color.primary.opacity(0.055)
                        : (rowIndex % 2 == 0 ? Color.primary.opacity(0.02) : Color.clear)
                )
                if rowIndex < rows.count - 1 {
                    Divider().gridCellUnsizedAxes(.horizontal)
                }
            }
        }
        .frame(maxWidth: compact ? .infinity : nil, alignment: .leading)
        .background(Color(uiColor: .secondarySystemBackground),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func inline(_ source: String) -> Text {
        guard var content = try? AttributedString(
            markdown: source,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) else { return Text(source) }
        for run in content.runs where run.inlinePresentationIntent?.contains(.code) == true {
            content[run.range].font = .system(size: max(12.5, bodySize - 1.5), design: .monospaced)
            content[run.range].backgroundColor = Color(uiColor: .tertiarySystemFill)
        }
        return Text(content)
    }
}

/// One fenced code block: syntax highlighting, horizontal scroll or wrap toggle, bounded height, and copy feedback.
private struct AssistantCodeBlock: View {
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .footnote) private var codeSize: CGFloat = 12.5
    let language: String
    let value: String
    let onExpandedChange: ((Bool) -> Void)?
    @State private var expanded: Bool
    @State private var wrapLines = false
    @State private var copied = false

    init(language: String, value: String, initialExpanded: Bool = false,
         onExpandedChange: ((Bool) -> Void)? = nil) {
        self.language = language
        self.value = value
        self.onExpandedChange = onExpandedChange
        _expanded = State(initialValue: initialExpanded)
    }

    var body: some View {
        let lines = MobileCodePreview.lineCount(value)
        let collapsible = MobileCodePreview.isCollapsible(value)
        let visible = MobileCodePreview.visible(value, expanded: expanded)
        let highlighted = MobileSyntaxHighlighter.highlight(visible, language: language, colorScheme: colorScheme)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Text(language.isEmpty ? "代码" : language)
                    .font(.system(.caption2, design: .monospaced).weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if lines > 1 {
                    Text("· \(lines) 行")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 4)
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { wrapLines.toggle() }
                    MobileHaptics.selection()
                } label: {
                    Image(systemName: wrapLines ? "text.alignleft" : "arrow.left.and.right")
                        .font(.caption2.weight(.medium))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(wrapLines ? Color.accentColor : Color.secondary)
                .accessibilityLabel(wrapLines ? "切换为横向滚动" : "切换为自动换行")
                Button {
                    UIPasteboard.general.string = value
                    MobileHaptics.impact(.light)
                    copied = true
                } label: {
                    Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "square.on.square")
                        .font(.caption2.weight(.medium))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(copied ? Color.green : Color.secondary)
                .accessibilityLabel(copied ? "已复制代码" : "复制代码")
            }
            .padding(.leading, 12)
            .padding(.trailing, 8)
            .frame(minHeight: 44)
            .background(Color.primary.opacity(0.04))
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(for: .milliseconds(1500))
                if !Task.isCancelled { copied = false }
            }
            Divider()
            ZStack(alignment: .bottom) {
                if wrapLines {
                    Text(highlighted)
                        .font(.system(size: codeSize, design: .monospaced))
                        .lineSpacing(3.5)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                } else {
                    ScrollView(.horizontal, showsIndicators: true) {
                        Text(highlighted)
                            .font(.system(size: codeSize, design: .monospaced))
                            .lineSpacing(3.5)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(12)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if collapsible && !expanded {
                    LinearGradient(
                        colors: [.clear, Color(uiColor: .secondarySystemBackground)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 28)
                    .allowsHitTesting(false)
                }
            }
            if collapsible {
                Divider()
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        expanded.toggle()
                    }
                    onExpandedChange?(expanded)
                    MobileHaptics.selection()
                } label: {
                    Label(expanded ? "收起代码" : "展开全部（\(lines) 行）",
                          systemImage: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .accessibilityLabel(expanded ? "收起代码" : "展开全部 \(lines) 行代码")
                .accessibilityValue(expanded ? "已展开" : "已收起")
            }
        }
        .background(Color(uiColor: .secondarySystemBackground),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// Inline copy button with transient confirmation feedback.
private struct AssistantCopyButton: View {
    let text: String
    let label: String
    let accessibilityLabel: String
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = text
            MobileHaptics.impact(.light)
            copied = true
        } label: {
            Label(copied ? "已复制" : label, systemImage: copied ? "checkmark" : "square.on.square")
                .font(.caption)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(copied ? Color.green : Color.secondary)
        .accessibilityLabel(copied ? "已复制" : accessibilityLabel)
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .milliseconds(1500))
            if !Task.isCancelled { copied = false }
        }
    }
}
