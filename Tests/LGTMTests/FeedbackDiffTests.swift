import Testing
@testable import LGTMApp

struct FeedbackDiffTests {
    let patch = """
        diff --git a/stats.tf b/stats.tf
        --- a/stats.tf
        +++ b/stats.tf
        @@ -8 +8 @@
        - owner = "real-time"
        + owner = "web"
        @@ -20,2 +20 @@
        -a
        -b
        +c
        """

    @Test func adjacentCommentsShowDifferentEvidence() {
        let owner = FeedbackDiff(patch, lines: 8...8)
        #expect(owner.rows == ["@@ -8 +8 @@", "- owner = \"real-time\"", "+ owner = \"web\""])
        let service = FeedbackDiff(patch, lines: 9...9)
        #expect(service.rows.isEmpty)
        #expect(service.filtered)
        #expect(FeedbackDiff(patch, lines: 21...22).rows.last == "+c")
    }

    @Test func insertionsAreDistinctFromReplacements() {
        let insertion = "@@ -7,0 +8,1 @@\n+new"
        #expect(FeedbackDiff(insertion, lines: 8...8).summary == "Added beside your comment")
        #expect(FeedbackDiff(insertion, lines: 9...9).rows.isEmpty)
        #expect(FeedbackDiff(patch, lines: nil).rows.first?.hasPrefix("diff") == true)
        #expect(FeedbackDiff("", lines: 8...8).rows.isEmpty)
    }
}
