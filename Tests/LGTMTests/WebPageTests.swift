import Testing
@testable import LGTMApp

struct WebPageTests {
    @MainActor @Test func pageInlinesItsStylesheetAndScripts() throws {
        let html = try #require(DiffPage.pageHTML())
        #expect(!html.contains("<script src=") && !html.contains("<link rel=\"stylesheet\""))
        #expect(html.contains("<style>\n:root") && html.contains("window.lgtm = {"))
        #expect(html.components(separatedBy: "\"use strict\";").count == 8)
    }

    @Test func githubDraftsAreKeptAcrossLaunches() {
        #expect(SavedDrafts.hasDrafts(#"{"github":{"composer":"LGTM","mode":"comment","replies":{}}}"#))
        #expect(SavedDrafts.hasDrafts(#"{"github":{"composer":"","replies":{"PRRT_1":"Fixed?"}}}"#))
        #expect(SavedDrafts.hasDrafts(#"{"github":{"composer":"","editing":{"id":"IC_1","kind":"IssueComment","text":""}}}"#))
        #expect(!SavedDrafts.hasDrafts(#"{"github":{"composer":"  ","mode":"review","verdict":"APPROVE","replies":{"PRRT_1":""},"editing":null}}"#))
        #expect(!SavedDrafts.hasDrafts(#"{"draftText":"","replyDrafts":{}}"#))
    }
}
