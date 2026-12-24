import Testing
@testable import LGTMApp

struct OversizedFilesTests {
    static let small = """
        diff --git a/a.txt b/a.txt
        --- a/a.txt
        +++ b/a.txt
        @@ -1 +1 @@
        -one
        +two

        """
    static let data = """
        diff --git a/data.csv b/data.csv
        deleted file mode 100644
        --- a/data.csv
        +++ /dev/null
        @@ -1,4 +0,0 @@
        -1
        -diff --git a/x b/x
        -3
        -4

        """

    @Test func leavesFilesThatFitAlone() {
        let cut = OversizedFiles.cut(Self.small + Self.data)
        #expect(cut.patch == Self.small + Self.data)
        #expect(cut.files.isEmpty)
    }

    @Test func cutsOnlyTheOversizedFileAndKeepsItsCounts() {
        let cut = OversizedFiles.cut(Self.small + Self.data + Self.small, maxLines: 3)
        #expect(cut.files == [.init(index: 1, adds: 0, dels: 4)])
        #expect(cut.patch == Self.small + """
            diff --git a/data.csv b/data.csv
            deleted file mode 100644
            --- a/data.csv
            +++ /dev/null
            @@ -1,4 +0,0 @@
            -1
            -diff --git a/x b/x
            \\ Too big to show in full: 2 more lines

            """ + Self.small)
        #expect(HiddenWhitespace.filter(cut.patch) == cut.patch)
    }

    @Test func cutsAtALineByBytes() {
        let cut = OversizedFiles.cut(Self.data, maxBytes: 20)
        #expect(cut.files == [.init(index: 0, adds: 0, dels: 4)])
        #expect(cut.patch.hasSuffix("@@ -1,4 +0,0 @@\n-1\n\\ Too big to show in full: 3 more lines\n"))
    }
}
