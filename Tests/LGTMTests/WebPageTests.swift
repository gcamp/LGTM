import JavaScriptCore
import Testing
@testable import LGTMApp

struct WebPageTests {
    @MainActor @Test func pageInlinesItsStylesheetAndScripts() throws {
        let html = try #require(DiffPage.pageHTML())
        #expect(!html.contains("<script src=") && !html.contains("<link rel=\"stylesheet\""))
        #expect(html.contains("<style>\n:root") && html.contains("window.lgtm = {"))
        #expect(html.components(separatedBy: "\"use strict\";").count == 11)
    }

    /// The page's scripts share one global scope, so a top-level name declared twice stops the later script from loading.
    @Test func everyScriptLoadsBesideTheOthers() throws {
        let page = try #require(WebResources.text("diff.html"))
        let names = page.matches(of: /<script src="(?<name>[\w.-]+)"><\/script>/).map { String($0.name) }
        let context = try #require(JSContext())
        for name in names {
            context.exception = nil
            context.evaluateScript(try #require(WebResources.text(name)))
            let error = context.exception?.objectForKeyedSubscript("name")?.toString()
            #expect(error != "SyntaxError", "\(name): \(context.exception?.toString() ?? "")")
        }
    }

    /// bodyHTML's signed attachment URLs expire, so images and videos load by id through the app and links use the upload URL.
    /// The iPhone app marks the page `phone`: one line-number column and no keyboard hints. The Mac keeps both.
    @Test func thePhoneGetsOneLineNumberAndNoKeyboardHints() throws {
        let mac = try Self.page(phone: false)
        #expect(mac.evaluateScript("numCellsHTML({ old: 4, new: 5 })")?.toString() == #"<td class="num">4</td><td class="num">5</td>"#)
        #expect(mac.evaluateScript("newCommentHTML()")?.toString().contains("⌘↩ saves; shift-click") == true)
        let phone = try Self.page(phone: true)
        #expect(phone.evaluateScript("numCellsHTML({ old: 4, new: 5 })")?.toString() == #"<td class="num">5</td>"#)
        #expect(phone.evaluateScript("numCellsHTML({ old: 4, new: null })")?.toString() == #"<td class="num">4</td>"#)
        #expect(phone.evaluateScript("newCommentHTML() + replyBoxHTML('c1')")?.toString().contains("⌘") == false)
        #expect(phone.evaluateScript("splitPathHTML('a/b/c.swift')")?.toString() == #"<span class="dir">a/<wbr>b/<wbr></span>c.swift"#)
    }

    /// The page's scripts over a stub document, as the Mac or, with `phone`, the iPhone app loads them.
    private static func page(phone: Bool) throws -> JSContext {
        let context = try #require(JSContext())
        context.evaluateScript("""
            var document = { documentElement: { classList: { contains(name) { return \(phone) && name === "phone"; } } },
              addEventListener() {}, getElementById() { return null; } };
            var window = { addEventListener() {}, webkit: { messageHandlers: {} } }; var ResizeObserver = function () {};
            """)
        let html = try #require(WebResources.text("diff.html"))
        for name in html.matches(of: /<script src="(?<name>[\w.-]+)"><\/script>/).map({ String($0.name) }) {
            context.evaluateScript(WebResources.text(name))
        }
        return context
    }

    /// The phone scrolls a review to its notification's event: the comment its link names, or the entry dated like it.
    @Test func aNotificationsEventIsFoundInTheTimeline() throws {
        let page = try Self.page(phone: true)
        page.evaluateScript("""
            const reply = { id: "reply", at: 5000000, url: "https://github.com/o/r/pull/7#discussion_r99" };
            const conv = { createdAt: 1000000, items: [
              { id: "review", kind: "review", at: 9000000, url: "https://github.com/o/r/pull/7#pullrequestreview-3", threads: [
                { id: "t", isResolved: true, comments: [{ id: "first", at: 8999000, url: "https://github.com/o/r/pull/7#discussion_r9" }, reply] }] },
              { id: "comment", kind: "comment", at: 7000000, url: "https://github.com/o/r/pull/7#issuecomment-1", threads: [] },
              { id: "commits", kind: "commits", at: 999000, threads: [] },
            ] };
            function found(anchor, at) { const entry = matchEvent(conv, { anchor, at }); return entry ? entry.id : "none"; }
            """)
        func found(_ anchor: String?, at: Int) -> String? {
            page.objectForKeyedSubscript("found").call(withArguments: [anchor ?? NSNull(), at])?.toString()
        }
        #expect(found("#issuecomment-1", at: 7_025_000) == "comment")
        #expect(found("#discussion_r9", at: 9_025_000) == "first")
        #expect(found("#discussion_r99", at: 9_025_000) == "reply")
        #expect(found("#issuecomment-2", at: 7_025_000) == "none")
        // A review's notification has no anchor, only its time.
        #expect(found(nil, at: 9_001_000) == "review")
        #expect(found(nil, at: 5_001_000) == "reply")
        #expect(found(nil, at: 20_000_000) == "none")
        // The PR just opened: its commits aren't the event.
        #expect(found(nil, at: 1_025_000) == "none")
    }

    @Test func githubAttachmentsLoadByTheirId() throws {
        let context = try #require(JSContext())
        context.evaluateScript(try #require(WebResources.text("markdown.js")))
        let id = "4a39da47-579b-4901-8090-d2a49d3ebd86"
        let signed = "https://private-user-images.githubusercontent.com/1643244/743686796-\(id).png?jwt=eyJ0"
        let upload = "https://github.com/user-attachments/assets/\(id)"
        func call(_ function: String, _ url: String) -> String? {
            context.objectForKeyedSubscript(function).call(withArguments: [url])?.toString()
        }
        #expect(call("mediaSource", signed) == "lgtm-asset://\(id)")
        #expect(call("mediaSource", upload) == "lgtm-asset://\(id)")
        #expect(call("githubAssetPage", signed) == upload)
        #expect(call("mediaSource", "https://example.com/a.png") == "https://example.com/a.png")
        #expect(GitHubAssets.id(of: URL(string: "lgtm-asset://\(id)")!) == id)
        #expect(GitHubAssets.id(of: URL(string: "lgtm-asset://not-an-id")!) == nil)
    }

    @Test func githubDraftsAreKeptAcrossLaunches() {
        #expect(SavedDrafts.hasDrafts(#"{"github":{"composer":"LGTM","mode":"comment","replies":{}}}"#))
        #expect(SavedDrafts.hasDrafts(#"{"github":{"composer":"","replies":{"PRRT_1":"Fixed?"}}}"#))
        #expect(SavedDrafts.hasDrafts(#"{"github":{"composer":"","editing":{"id":"IC_1","kind":"IssueComment","text":""}}}"#))
        #expect(!SavedDrafts.hasDrafts(#"{"github":{"composer":"  ","mode":"review","verdict":"APPROVE","replies":{"PRRT_1":""},"editing":null}}"#))
        #expect(!SavedDrafts.hasDrafts(#"{"draftText":"","replyDrafts":{}}"#))
    }
}
