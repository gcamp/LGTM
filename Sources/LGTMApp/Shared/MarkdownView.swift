import AppKit
import SwiftUI

/// Renders the block structure NOTES.md uses (headings, lists, tables, code, quotes, paragraphs) with inline markdown.
struct MarkdownView: View {
    let markdown: String

    var body: some View {
        let blocks = MarkdownCache.blocks(markdown)
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(blocks.indices, id: \.self) { index in
                MarkdownBlockView(block: blocks[index])
                    .padding(.top, index == 0 ? 0 : Self.spacing(after: blocks[index - 1], before: blocks[index]))
            }
        }
        .textSelection(.enabled)
    }

    /// Room above `block`: wide before a heading, tight between list items, a paragraph's worth elsewhere.
    static func spacing(after previous: MarkdownBlock, before block: MarkdownBlock) -> CGFloat {
        switch (previous, block) {
        case (_, .heading(let level, _)): level <= 2 ? 26 : 18
        case (.heading, _): 8
        case (.listItem, .listItem): 6
        case (.listItem, _) where block.indent > 0: 8
        default: 12
        }
    }
}

private struct MarkdownBlockView: View {
    let block: MarkdownBlock

    /// The widest a run of text gets, so lines stay easy to follow; tables and code may go wider.
    static let measure: CGFloat = 660
    /// How far each list level indents, which is also where an item's text starts after its marker.
    static let listStep: CGFloat = 22

    var body: some View {
        switch block {
        case .heading(let level, let text):
            Text(MarkdownCache.inline(text))
                .font(Self.headingFont(level))
                .foregroundStyle(level >= 4 ? .secondary : .primary)
                .frame(maxWidth: Self.measure, alignment: .leading)
        case .paragraph(let indent, let text):
            prose(text).padding(.leading, Self.inset(indent))
        case .listItem(let indent, let marker, let text):
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                markerView(marker, level: indent).frame(width: Self.listStep, alignment: .leading)
                prose(text)
            }
            .padding(.leading, Self.inset(indent))
        case .quote(let text):
            prose(text)
                .foregroundStyle(.secondary)
                .padding(.leading, 12)
                .overlay(alignment: .leading) { Capsule().fill(.quaternary).frame(width: 3) }
        case .code(let indent, let text):
            Text(text)
                .font(.callout.monospaced())
                .lineSpacing(2)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: Self.measure, alignment: .leading)
                .background(Color.primary.opacity(0.045), in: .rect(cornerRadius: 6))
                .padding(.leading, Self.inset(indent))
        case .table(let indent, let table):
            MarkdownTableView(table: table).padding(.leading, Self.inset(indent))
        case .rule:
            Divider().frame(maxWidth: Self.measure).padding(.vertical, 4)
        }
    }

    private func prose(_ text: String) -> some View {
        Text(MarkdownCache.inline(text))
            .lineSpacing(3)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: Self.measure, alignment: .leading)
    }

    @ViewBuilder private func markerView(_ marker: MarkdownBlock.ListMarker, level: Int) -> some View {
        switch marker {
        case .bullet:
            Text(["•", "◦", "▪"][level % 3])
                .foregroundStyle(.secondary)
                .scaleEffect(1.3)
                .padding(.leading, 6)
        case .number(let number):
            Text(number).monospacedDigit().foregroundStyle(.secondary)
        case .task(let done):
            Image(systemName: done ? "checkmark.square.fill" : "square")
                .foregroundStyle(done ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .imageScale(.small)
                .padding(.leading, 1)
        }
    }

    private static func inset(_ indent: Int) -> CGFloat {
        CGFloat(indent) * listStep
    }

    private static func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: .title.weight(.semibold)
        case 2: .title2.weight(.semibold)
        case 3: .title3.weight(.semibold)
        default: .headline
        }
    }
}

/// A pipe table at its content's width, with a bold header row and hairlines between rows.
private struct MarkdownTableView: View {
    let table: MarkdownTable

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
            if !table.header.isEmpty {
                row(table.header).fontWeight(.semibold)
            }
            ForEach(table.rows.indices, id: \.self) { index in
                if index > 0 || !table.header.isEmpty { Divider().gridCellUnsizedAxes(.horizontal) }
                row(table.rows[index])
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.separator) }
    }

    private func row(_ cells: [String]) -> some View {
        GridRow {
            ForEach(cells.indices, id: \.self) { column in
                Text(MarkdownCache.inline(cells[column]))
                    .monospacedDigit()
                    .multilineTextAlignment(Self.textAlignment(table.alignments[column]))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .gridColumnAlignment(Self.alignment(table.alignments[column]))
            }
        }
    }

    private static func alignment(_ alignment: MarkdownTable.Alignment) -> HorizontalAlignment {
        switch alignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }

    private static func textAlignment(_ alignment: MarkdownTable.Alignment) -> TextAlignment {
        switch alignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }
}

/// Parsed notes and inline markdown by their text, so a page opened again doesn't parse them again.
@MainActor
enum MarkdownCache {
    private static var documents: [String: [MarkdownBlock]] = [:]
    private static var inlines: [String: AttributedString] = [:]
    private static let limit = 4000
    /// Tints code spans the way a code block is, in light and dark.
    private static let codeBackground = Color(nsColor: .quaternaryLabelColor).opacity(0.6)

    static func blocks(_ markdown: String) -> [MarkdownBlock] {
        if let blocks = documents[markdown] { return blocks }
        if documents.count >= limit / 100 { documents = [:] }
        let blocks = MarkdownBlock.parse(markdown)
        documents[markdown] = blocks
        return blocks
    }

    static func inline(_ text: String) -> AttributedString {
        if let string = inlines[text] { return string }
        if inlines.count >= limit { inlines = [:] }
        var string = AttributedString(inlineMarkdown: text)
        let codeRanges = string.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }.map(\.range)
        for range in codeRanges {
            string[range].backgroundColor = codeBackground
        }
        inlines[text] = string
        return string
    }
}
