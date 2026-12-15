import Foundation

/// NOTES.md as the HTML GitHub renders for it. Notes come from agent sessions, so every piece of text is escaped,
/// raw HTML is never passed through and only http(s) and mailto links are kept.
enum MarkdownHTML {
    static func render(_ markdown: String) -> String {
        render(MarkdownDocument.parse(markdown))
    }

    static func render(_ document: MarkdownDocument) -> String {
        var html = ""
        for node in MarkdownTree(document).root.children {
            append(node, to: &html)
        }
        return html
    }

    static func escape(_ text: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(text.utf8.count)
        for character in text {
            switch character {
            case "&": escaped += "&amp;"
            case "<": escaped += "&lt;"
            case ">": escaped += "&gt;"
            case "\"": escaped += "&quot;"
            case "'": escaped += "&#39;"
            default: escaped.append(character)
            }
        }
        return escaped
    }

    static func inline(_ text: String) -> String {
        var renderer = InlineMarkdown()
        return renderer.render(text)
    }

    private static func append(_ node: MarkdownTree.Node, to html: inout String) {
        switch node {
        case .block(let block): append(block, to: &html)
        case .list(let list): append(list, to: &html)
        }
    }

    private static func append(_ list: MarkdownTree.List, to html: inout String) {
        let tag = list.ordered ? "ol" : "ul"
        html += "<\(tag)"
        if let start = list.start, start != 1 { html += " start=\"\(start)\"" }
        if list.items.contains(where: \.isTask) { html += " class=\"contains-task-list\"" }
        html += ">\n"
        for item in list.items {
            html += item.isTask ? "<li class=\"task-list-item\">" : "<li>"
            if list.loose { html += "<p>" }
            if case .task(let done) = item.marker {
                html += "<input type=\"checkbox\" class=\"task-list-item-checkbox\" disabled\(done ? " checked" : "")> "
            }
            html += inline(item.text)
            if list.loose { html += "</p>" }
            if !item.children.isEmpty { html += "\n" }
            for child in item.children {
                append(child, to: &html)
            }
            html += "</li>\n"
        }
        html += "</\(tag)>\n"
    }

    private static func append(_ block: MarkdownBlock, to html: inout String) {
        switch block {
        case .heading(let level, let text):
            html += "<h\(level)>\(inline(text))</h\(level)>\n"
        case .paragraph(_, let text):
            html += "<p>\(inline(text))</p>\n"
        case .listItem(_, _, let text):
            html += "<p>\(inline(text))</p>\n"
        case .quote(let text):
            html += "<blockquote>\n"
            for paragraph in text.components(separatedBy: "\n") where !paragraph.isEmpty {
                html += "<p>\(inline(paragraph))</p>\n"
            }
            html += "</blockquote>\n"
        case .code(_, let text):
            html += "<pre><code>\(escape(text))</code></pre>\n"
        case .table(_, let table):
            append(table, to: &html)
        case .rule:
            html += "<hr>\n"
        }
    }

    private static func append(_ table: MarkdownTable, to html: inout String) {
        html += "<table>\n"
        if !table.header.isEmpty {
            html += "<thead>\n" + row(table.header, cell: "th", table: table) + "</thead>\n"
        }
        if !table.rows.isEmpty {
            html += "<tbody>\n" + table.rows.map { row($0, cell: "td", table: table) }.joined() + "</tbody>\n"
        }
        html += "</table>\n"
    }

    private static func row(_ cells: [String], cell tag: String, table: MarkdownTable) -> String {
        var html = "<tr>\n"
        for (column, text) in cells.enumerated() {
            let align = switch column < table.alignments.count ? table.alignments[column] : nil {
            case .leading: " align=\"left\""
            case .center: " align=\"center\""
            case .trailing: " align=\"right\""
            case nil: ""
            }
            html += "<\(tag)\(align)>\(inline(text))</\(tag)>\n"
        }
        return html + "</tr>\n"
    }
}

/// The flat blocks nested the way the HTML nests them: lists hold items, items hold what is indented under them.
struct MarkdownTree {
    enum Node {
        case block(MarkdownBlock)
        case list(List)
    }

    final class List {
        let ordered: Bool
        let start: Int?
        var items: [Item] = []
        /// A blank line separates its items or an item's blocks, so GitHub wraps each item's text in a paragraph.
        var loose = false

        init(_ marker: MarkdownBlock.ListMarker) {
            if case .number(let number) = marker {
                ordered = true
                start = Int(number.dropLast())
            } else {
                ordered = false
                start = nil
            }
        }

        func accepts(_ marker: MarkdownBlock.ListMarker) -> Bool {
            if case .number = marker { return ordered }
            return !ordered
        }
    }

    final class Item {
        let marker: MarkdownBlock.ListMarker
        let text: String
        var children: [Node] = []

        init(marker: MarkdownBlock.ListMarker, text: String) {
            self.marker = marker
            self.text = text
        }

        var isTask: Bool {
            if case .task = marker { return true }
            return false
        }
    }

    /// Holds the top-level nodes the way an item holds its children.
    let root = Item(marker: .bullet, text: "")
    /// The lists still open, one per level.
    private var open: [List] = []

    init(_ document: MarkdownDocument) {
        for (index, block) in document.blocks.enumerated() {
            add(block, afterBlank: document.afterBlank.contains(index))
        }
    }

    private mutating func add(_ block: MarkdownBlock, afterBlank: Bool) {
        let level = min(block.indent, open.count)
        guard case .listItem(_, let marker, let text) = block else {
            open.removeLast(open.count - level)
            if afterBlank && level > 0 { open[level - 1].loose = true }
            container(level).children.append(.block(block))
            return
        }
        open.removeLast(open.count - min(open.count, level + 1))
        let item = Item(marker: marker, text: text)
        if level < open.count, open[level].accepts(marker) {
            if afterBlank { open[level].loose = true }
            open[level].items.append(item)
            return
        }
        if level < open.count { open.removeLast() }
        if afterBlank && level > 0 { open[level - 1].loose = true }
        let list = List(marker)
        list.items.append(item)
        container(level).children.append(.list(list))
        open.append(list)
    }

    /// The item a block at `level` goes in: the last item of the list one level up, or the root.
    private func container(_ level: Int) -> Item {
        level == 0 ? root : open[level - 1].items[open[level - 1].items.count - 1]
    }
}

/// Inline Markdown to HTML. Code spans, escapes and links are rendered first and set aside behind \0 markers, so
/// escaping and emphasis can't reach into them.
private struct InlineMarkdown {
    private var stash: [String] = []

    mutating func render(_ text: String) -> String {
        var source = text.replacingOccurrences(of: "\u{0}", with: "")
        source = source.replacing(/(`+)(.+?)\1(?!`)/) { stashed("<code>\(MarkdownHTML.escape(Self.codeText(String($0.2))))</code>") }
        source = source.replacing(/\\([!-\/:-@\[-`{-~])/) { stashed(MarkdownHTML.escape(String($0.1))) }
        source = source.replacing(/!?\[([^\]]*)\]\(((?:[^()\s]|\([^()\s]*\))+)(?:\s+"[^"]*")?\)/) { match in
            let url = String(match.2)
            guard Self.isSafe(url) else { return String(match.1) }
            let label = Self.emphasis(MarkdownHTML.escape(String(match.1)))
            return stashed("<a href=\"\(MarkdownHTML.escape(url))\">\(label.isEmpty ? MarkdownHTML.escape(url) : label)</a>")
        }
        source = source.replacing(/<((?:https?:\/\/|mailto:)[^\s<>]+)>/) { stashed(Self.anchor(String($0.1), text: String($0.1))) }
        source = source.replacing(/(^|[\s(*_~"'])((?:https?:\/\/|www\.)[^\s<\x{0}]+)/) { match in
            let (url, rest) = Self.trimmed(String(match.2))
            let href = url.hasPrefix("www.") ? "http://" + url : url
            return String(match.1) + stashed(Self.anchor(href, text: url)) + rest
        }
        var html = Self.emphasis(MarkdownHTML.escape(source))
        // A link label may hold a code span, so expand until no marker is left.
        for _ in 0..<3 where html.contains("\u{0}") {
            html = html.replacing(/\x{0}(\d+)\x{0}/) { stash[Int($0.1) ?? 0] }
        }
        return html
    }

    private mutating func stashed(_ html: String) -> String {
        stash.append(html)
        return "\u{0}\(stash.count - 1)\u{0}"
    }

    /// Bold, italic and strikethrough, over text already escaped.
    private static func emphasis(_ html: String) -> String {
        html
            .replacing(/\*\*(\S(?:.*?\S)?)\*\*/) { "<strong>\($0.1)</strong>" }
            .replacing(/(^|\W)__(\S(?:.*?\S)?)__(?!\w)/) { "\($0.1)<strong>\($0.2)</strong>" }
            .replacing(/(^|[^\w*])\*(\S(?:[^*]*?\S)?)\*(?![\w*])/) { "\($0.1)<em>\($0.2)</em>" }
            .replacing(/(^|\W)_(\S(?:[^_]*?\S)?)_(?!\w)/) { "\($0.1)<em>\($0.2)</em>" }
            .replacing(/~~(\S(?:.*?\S)?)~~/) { "<del>\($0.1)</del>" }
    }

    private static func anchor(_ url: String, text: String) -> String {
        "<a href=\"\(MarkdownHTML.escape(url))\">\(MarkdownHTML.escape(text))</a>"
    }

    private static func isSafe(_ url: String) -> Bool {
        url.wholeMatch(of: /(?i)(https?:\/\/|mailto:).+/) != nil
    }

    /// A code span drops one space on each side when both sides have one, as CommonMark does.
    private static func codeText(_ text: String) -> String {
        guard text.count > 2, text.hasPrefix(" "), text.hasSuffix(" "), text.contains(where: { $0 != " " }) else { return text }
        return String(text.dropFirst().dropLast())
    }

    /// A bare URL without the punctuation that ends its sentence, and an unbalanced closing parenthesis.
    private static func trimmed(_ match: String) -> (url: String, rest: String) {
        var url = Substring(match)
        while let last = url.last {
            let unbalanced = last == ")" && url.filter { $0 == ")" }.count > url.filter { $0 == "(" }.count
            guard ".,:;!?*_~'\"".contains(last) || unbalanced else { break }
            url = url.dropLast()
        }
        return (String(url), String(match.dropFirst(url.count)))
    }
}
