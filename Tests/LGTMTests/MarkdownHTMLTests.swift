import Testing
@testable import LGTMApp

struct MarkdownHTMLTests {
    @Test func escapesTextAndNeverPassesHTMLThrough() {
        let html = MarkdownHTML.render("""
        # <script>alert(1)</script>

        A & B <img src=x onerror="alert(1)"> `<b>` and [x](javascript:alert(1))

        ```
        </code></pre><script>
        ```
        """)
        #expect(!html.contains("<script") && !html.contains("<img") && !html.contains("<b>"))
        #expect(html.contains("<h1>&lt;script&gt;alert(1)&lt;/script&gt;</h1>"))
        #expect(html.contains("<p>A &amp; B &lt;img src=x onerror=&quot;alert(1)&quot;&gt; <code>&lt;b&gt;</code> and x</p>"))
        #expect(html.contains("<pre><code>&lt;/code&gt;&lt;/pre&gt;&lt;script&gt;</code></pre>"))
    }

    @Test func linksOnlyWebAndMailAddresses() {
        #expect(MarkdownHTML.inline("[docs](https://example.com/a?b=1&c=\"2\")")
            == "<a href=\"https://example.com/a?b=1&amp;c=&quot;2&quot;\">docs</a>")
        #expect(MarkdownHTML.inline("see (https://claude.ai/artifact/Rof).") == "see (<a href=\"https://claude.ai/artifact/Rof\">https://claude.ai/artifact/Rof</a>).")
        #expect(MarkdownHTML.inline("<mailto:a@b.c>") == "<a href=\"mailto:a@b.c\">mailto:a@b.c</a>")
        #expect(MarkdownHTML.inline("[local](docs/v3.md) [js](javascript:x)") == "local js")
        #expect(MarkdownHTML.inline("[**bold** `code`](https://x.y)") == "<a href=\"https://x.y\"><strong>bold</strong> <code>code</code></a>")
    }

    @Test func rendersInlineMarkup() {
        #expect(MarkdownHTML.inline("**On 30 Nov** *new* _it_ ~~old~~ snake_case_name 2 * 3 * 4")
            == "<strong>On 30 Nov</strong> <em>new</em> <em>it</em> <del>old</del> snake_case_name 2 * 3 * 4")
        #expect(MarkdownHTML.inline("`a ** b` \\*literal\\*") == "<code>a ** b</code> *literal*")
        #expect(MarkdownHTML.inline("`` `tick` ``") == "<code>`tick`</code>")
    }

    @Test func rendersTablesWithGitHubAlignment() {
        let html = MarkdownHTML.render("""
        | Measure | Before | Notes |
        |---|---:|:---:|
        | Total CPU | 3.84 cores | a \\| b |
        """)
        #expect(html == """
        <table>
        <thead>
        <tr>
        <th>Measure</th>
        <th align="right">Before</th>
        <th align="center">Notes</th>
        </tr>
        </thead>
        <tbody>
        <tr>
        <td>Total CPU</td>
        <td align="right">3.84 cores</td>
        <td align="center">a | b</td>
        </tr>
        </tbody>
        </table>

        """)
    }

    @Test func nestsListsAndKeepsTightOnesWithoutParagraphs() {
        let html = MarkdownHTML.render("""
        3. third
           - nested `code`
             - deeper
        4. fourth
        - bullet after numbers
        """)
        #expect(html == """
        <ol start="3">
        <li>third
        <ul>
        <li>nested <code>code</code>
        <ul>
        <li>deeper</li>
        </ul>
        </li>
        </ul>
        </li>
        <li>fourth</li>
        </ol>
        <ul>
        <li>bullet after numbers</li>
        </ul>

        """)
    }

    @Test func wrapsLooseItemsAndTheirBlocksInParagraphs() {
        let html = MarkdownHTML.render("""
        - bpinCreator in production:

          | Measure | Before |
          |---|---|
          | Workers | 5 |

          There were no restarts.
        - next
        """)
        #expect(html.hasPrefix("<ul>\n<li><p>bpinCreator in production:</p>\n<table>"))
        #expect(html.hasSuffix("</table>\n<p>There were no restarts.</p>\n</li>\n<li><p>next</p></li>\n</ul>\n"))
    }

    @Test func rendersTaskItemsWithDisabledCheckboxes() {
        let html = MarkdownHTML.render("- [ ] open\n- [x] done\n- plain")
        #expect(html == """
        <ul class="contains-task-list">
        <li class="task-list-item"><input type="checkbox" class="task-list-item-checkbox" disabled> open</li>
        <li class="task-list-item"><input type="checkbox" class="task-list-item-checkbox" disabled checked> done</li>
        <li>plain</li>
        </ul>

        """)
    }

    @Test func splitsQuoteParagraphsAndRendersRules() {
        #expect(MarkdownHTML.render("> one\n> two\n>\n> three\n\n---")
            == "<blockquote>\n<p>one two</p>\n<p>three</p>\n</blockquote>\n<hr>\n")
    }

    @MainActor @Test func notesPageInlinesItsStylesAndBlocksScripts() throws {
        let page = MarkdownPage.document("<p>x</p>", style: .document)
        #expect(page.contains("<body class=\"document\"><article class=\"md\">\n<p>x</p></article>"))
        #expect(page.contains("<style>\n:root") && page.contains(".md h1, .md h2") && !page.contains("<link"))
        #expect(page.contains("Content-Security-Policy\" content=\"default-src 'none'; style-src 'unsafe-inline'\""))
    }
}
