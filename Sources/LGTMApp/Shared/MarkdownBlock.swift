import Foundation

/// One block of NOTES.md. `indent` is the list level a block sits under: 0 outside lists, 1 inside a top-level item.
enum MarkdownBlock: Hashable {
    case heading(Int, String)
    case paragraph(indent: Int, String)
    case listItem(indent: Int, marker: ListMarker, String)
    case quote(String)
    case code(indent: Int, String)
    case table(indent: Int, MarkdownTable)
    case rule

    enum ListMarker: Hashable {
        case bullet
        case number(String)
        case task(done: Bool)
    }

    var indent: Int {
        switch self {
        case .paragraph(let indent, _), .listItem(let indent, _, _), .code(let indent, _), .table(let indent, _): indent
        case .heading, .quote, .rule: 0
        }
    }

    static func parse(_ markdown: String) -> [MarkdownBlock] {
        MarkdownDocument.parse(markdown).blocks
    }
}

/// Parsed NOTES.md: its blocks, and which of them a blank line precedes, which makes a list loose.
struct MarkdownDocument: Hashable {
    var blocks: [MarkdownBlock]
    var afterBlank: Set<Int>

    static func parse(_ markdown: String) -> MarkdownDocument {
        var parser = MarkdownParser()
        for line in markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            parser.read(line)
        }
        return parser.finish()
    }
}

/// A pipe table. `header` is empty when the table has no separator row; a nil alignment is the default, as on GitHub.
struct MarkdownTable: Hashable {
    enum Alignment: Hashable { case leading, center, trailing }

    var header: [String]
    var rows: [[String]]
    var alignments: [Alignment?]

    init(lines: [String]) {
        var rows = lines.map(Self.cells)
        var explicit: [Alignment?] = []
        if rows.count > 1, let separator = Self.alignments(rows[1]) {
            header = rows[0]
            explicit = separator
            rows.removeFirst(2)
        } else {
            header = []
        }
        let columns = ([header] + rows).map(\.count).max() ?? 0
        let body = rows.map { Self.padded($0, to: columns) }
        header = header.isEmpty ? [] : Self.padded(header, to: columns)
        self.rows = body
        alignments = (0..<columns).map { $0 < explicit.count ? explicit[$0] : nil }
    }

    /// The cells between a row's pipes, with `\|` kept as a literal pipe.
    static func cells(_ line: String) -> [String] {
        var cells: [String] = []
        var cell = ""
        var escaped = false
        for character in line.trimmingCharacters(in: .whitespaces) {
            if escaped {
                cell.append(character == "|" ? "|" : "\\\(character)")
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "|" {
                cells.append(cell)
                cell = ""
            } else {
                cell.append(character)
            }
        }
        if escaped { cell.append("\\") }
        cells.append(cell)
        if cells.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { cells.removeFirst() }
        if cells.count > 1, cells.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { cells.removeLast() }
        return cells.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// Each column's alignment from a `|:---|---:|` row (nil where it has no colon), or nil when `cells` isn't one.
    private static func alignments(_ cells: [String]) -> [Alignment?]? {
        var alignments: [Alignment?] = []
        for cell in cells {
            guard cell.wholeMatch(of: /:?-+:?/) != nil else { return nil }
            switch (cell.hasPrefix(":"), cell.hasSuffix(":")) {
            case (true, true): alignments.append(.center)
            case (false, true): alignments.append(.trailing)
            case (true, false): alignments.append(.leading)
            case (false, false): alignments.append(nil)
            }
        }
        return alignments
    }

    private static func padded(_ row: [String], to count: Int) -> [String] {
        row + Array(repeating: "", count: max(0, count - row.count))
    }
}

/// Reads NOTES.md a line at a time, holding the open paragraph, quote, table or code fence until a line ends it.
struct MarkdownParser {
    private var blocks: [MarkdownBlock] = []
    private var afterBlank: Set<Int> = []
    /// A blank line was read since the last block started.
    private var blankPending = false
    /// The open paragraph, quote, table or code fence started after a blank line.
    private var openAfterBlank = false
    private var paragraph: [String] = []
    private var paragraphIndent = 0
    private var quote = ""
    private var table: [String] = []
    private var tableIndent = 0
    private var code: [String]?
    private var codeIndent = 0
    /// The spaces before the opening fence, taken off each of its lines.
    private var codeColumn = 0
    /// The level of the last list item while its list is open; indented lines below it belong to it.
    private var listLevel: Int?
    /// The previous line was a list item's text, so plain text right below it continues that item.
    private var continuesItem = false

    mutating func read(_ raw: String) {
        let line = raw.trimmingCharacters(in: .whitespaces)
        let spaces = raw.prefix { $0 == " " }.count
        if code != nil {
            readCode(raw, trimmed: line, spaces: spaces)
            return
        }
        if line.hasPrefix("|") {
            if table.isEmpty {
                flushParagraph()
                flushQuote()
                tableIndent = level(spaces)
                openAfterBlank = takeBlank()
            }
            table.append(line)
            continuesItem = false
            return
        }
        flushTable()
        if line.hasPrefix(">") {
            flushParagraph()
            if quote.isEmpty { openAfterBlank = takeBlank() }
            appendQuote(String(line.dropFirst()).trimmingCharacters(in: .whitespaces))
            listLevel = nil
            continuesItem = false
            return
        }
        flushQuote()
        if line.isEmpty {
            flushParagraph()
            blankPending = true
            continuesItem = false
        } else if line.hasPrefix("```") {
            flushParagraph()
            openAfterBlank = takeBlank()
            code = []
            codeColumn = spaces
            codeIndent = level(spaces)
            continuesItem = false
        } else if let block = Self.standalone(line) {
            flushParagraph()
            append(block, afterBlank: takeBlank())
            listLevel = nil
            continuesItem = false
        } else if let (marker, text) = Self.listItem(line) {
            flushParagraph()
            let indent = min(spaces / 2, (listLevel ?? -1) + 1)
            append(.listItem(indent: indent, marker: marker, text), afterBlank: takeBlank())
            listLevel = indent
            continuesItem = true
        } else if continuesItem, case .listItem(let indent, let marker, let text) = blocks.last {
            blocks[blocks.count - 1] = .listItem(indent: indent, marker: marker, text + " " + line)
        } else {
            if paragraph.isEmpty {
                openAfterBlank = takeBlank()
                paragraphIndent = level(spaces)
                if paragraphIndent == 0 { listLevel = nil }
            }
            paragraph.append(line)
        }
    }

    mutating func finish() -> MarkdownDocument {
        if let code { append(.code(indent: codeIndent, code.joined(separator: "\n")), afterBlank: openAfterBlank) }
        code = nil
        flushTable()
        flushQuote()
        flushParagraph()
        return MarkdownDocument(blocks: blocks, afterBlank: afterBlank)
    }

    private mutating func append(_ block: MarkdownBlock, afterBlank blank: Bool) {
        if blank { afterBlank.insert(blocks.count) }
        blocks.append(block)
    }

    private mutating func takeBlank() -> Bool {
        defer { blankPending = false }
        return blankPending
    }

    private mutating func readCode(_ raw: String, trimmed line: String, spaces: Int) {
        if line.hasPrefix("```") {
            append(.code(indent: codeIndent, (code ?? []).joined(separator: "\n")), afterBlank: openAfterBlank)
            code = nil
        } else {
            code?.append(String(raw.dropFirst(min(spaces, codeColumn))))
        }
    }

    /// The list level an indented line continues, 0 when no list is open.
    private func level(_ spaces: Int) -> Int {
        guard spaces >= 2, let listLevel else { return 0 }
        return min(spaces / 2, listLevel + 1)
    }

    /// A heading or a rule.
    private static func standalone(_ line: String) -> MarkdownBlock? {
        if let match = line.wholeMatch(of: /(#{1,6})\s+(.*)/) { return .heading(match.1.count, String(match.2)) }
        if line.wholeMatch(of: /(-\s*){3,}|(\*\s*){3,}|(_\s*){3,}/) != nil { return .rule }
        return nil
    }

    private static func listItem(_ line: String) -> (MarkdownBlock.ListMarker, String)? {
        if let match = line.wholeMatch(of: /[-*+]\s+(.*)/) {
            let text = String(match.1)
            if let task = text.wholeMatch(of: /\[([ xX])\]\s+(.*)/) {
                return (.task(done: task.1 != " "), String(task.2))
            }
            return (.bullet, text)
        }
        if let match = line.wholeMatch(of: /(\d+[.)])\s+(.*)/) { return (.number(String(match.1)), String(match.2)) }
        return nil
    }

    private mutating func appendQuote(_ text: String) {
        if text.isEmpty {
            if !quote.isEmpty { quote += "\n" }
        } else {
            quote += quote.isEmpty || quote.hasSuffix("\n") ? text : " " + text
        }
    }

    private mutating func flushParagraph() {
        guard !paragraph.isEmpty else { return }
        append(.paragraph(indent: paragraphIndent, paragraph.joined(separator: " ")), afterBlank: openAfterBlank)
        paragraph = []
    }

    private mutating func flushQuote() {
        guard !quote.isEmpty else { return }
        append(.quote(quote.trimmingCharacters(in: .newlines)), afterBlank: openAfterBlank)
        quote = ""
    }

    private mutating func flushTable() {
        guard !table.isEmpty else { return }
        append(.table(indent: tableIndent, MarkdownTable(lines: table)), afterBlank: openAfterBlank)
        table = []
    }
}
