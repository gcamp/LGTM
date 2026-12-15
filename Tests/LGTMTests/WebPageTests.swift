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

    @Test func githubDraftsAreKeptAcrossLaunches() {
        #expect(SavedDrafts.hasDrafts(#"{"github":{"composer":"LGTM","mode":"comment","replies":{}}}"#))
        #expect(SavedDrafts.hasDrafts(#"{"github":{"composer":"","replies":{"PRRT_1":"Fixed?"}}}"#))
        #expect(SavedDrafts.hasDrafts(#"{"github":{"composer":"","editing":{"id":"IC_1","kind":"IssueComment","text":""}}}"#))
        #expect(!SavedDrafts.hasDrafts(#"{"github":{"composer":"  ","mode":"review","verdict":"APPROVE","replies":{"PRRT_1":""},"editing":null}}"#))
        #expect(!SavedDrafts.hasDrafts(#"{"draftText":"","replyDrafts":{}}"#))
    }
}
