import Testing
@testable import LGTMApp

struct MarkdownBlockTests {
    @Test func readsTablesWithTheirHeaderAndNumericColumns() {
        let blocks = MarkdownBlock.parse("""
        | Measure | Before | Notes |
        |---|---|:---:|
        | Total CPU | 3.84 cores | ok |
        | Working set | **1,209 MiB** | a \\| b |
        """)
        guard case .table(0, let table) = blocks.first, blocks.count == 1 else {
            Issue.record("not a single table: \(blocks)")
            return
        }
        #expect(table.header == ["Measure", "Before", "Notes"])
        #expect(table.rows == [["Total CPU", "3.84 cores", "ok"], ["Working set", "**1,209 MiB**", "a | b"]])
        #expect(table.alignments == [.leading, .trailing, .center])
    }

    @Test func keepsATableAndTheTextBelowItInsideTheirListItem() {
        let blocks = MarkdownBlock.parse("""
        - bpinCreator in production:

          | Measure | Before |
          |---|---|
          | Workers | 5 |

          There were no restarts.
        - next
        """)
        #expect(blocks.map(\.indent) == [0, 1, 1, 0])
        #expect(blocks.last == .listItem(indent: 0, marker: .bullet, "next"))
        #expect(blocks[2] == .paragraph(indent: 1, "There were no restarts."))
    }

    @Test func nestsListsAndReadsTasks() {
        let blocks = MarkdownBlock.parse("""
        1. Land the readers
           - widgetLibServer
               - deeper than one level down
        - [ ] open
        - [x] done
        """)
        #expect(blocks == [
            .listItem(indent: 0, marker: .number("1."), "Land the readers"),
            .listItem(indent: 1, marker: .bullet, "widgetLibServer"),
            .listItem(indent: 2, marker: .bullet, "deeper than one level down"),
            .listItem(indent: 0, marker: .task(done: false), "open"),
            .listItem(indent: 0, marker: .task(done: true), "done"),
        ])
    }

    @Test func joinsALineRightBelowAListItemIntoIt() {
        let blocks = MarkdownBlock.parse("- first line\n  wraps here\n\nA paragraph")
        #expect(blocks == [.listItem(indent: 0, marker: .bullet, "first line wraps here"), .paragraph(indent: 0, "A paragraph")])
    }

    @Test func joinsQuoteLinesAndStripsACodeFenceIndent() {
        let blocks = MarkdownBlock.parse("> one\n> two\n\n- item\n\n  ```\n  let a = 1\n    b\n  ```\n---")
        #expect(blocks == [
            .quote("one two"),
            .listItem(indent: 0, marker: .bullet, "item"),
            .code(indent: 1, "let a = 1\n  b"),
            .rule,
        ])
    }
}
