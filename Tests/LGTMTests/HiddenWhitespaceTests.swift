import Foundation
import LGTMCore
import Testing
@testable import LGTMApp

struct HiddenWhitespaceTests {
    @Test func reindentedFileKeepsOnlyItsHeader() {
        let patch = """
            diff --git a/x.swift b/x.swift
            index 1111111..2222222 100644
            --- a/x.swift
            +++ b/x.swift
            @@ -1,3 +1,3 @@ struct X {
             a
            -  b
            +    b
             c

            """
        #expect(HiddenWhitespace.filter(patch) == """
            diff --git a/x.swift b/x.swift
            index 1111111..2222222 100644
            --- a/x.swift
            +++ b/x.swift

            """)
    }

    @Test func leavesHunksWithoutWhitespaceOnlyLinesAlone() {
        let patch = """
            diff --git a/new.txt b/new.txt
            new file mode 100644
            --- /dev/null
            +++ b/new.txt
            @@ -0,0 +1,2 @@
            +one
            +two
            diff --git a/x.txt b/x.txt
            --- a/x.txt
            +++ b/x.txt
            @@ -4 +4 @@ heading
            -old
            +new
            \\ No newline at end of file

            """
        #expect(HiddenWhitespace.filter(patch) == patch)
    }

    @Test func alignsChangedBlocksByTextWithoutWhitespace() {
        let steps = HiddenWhitespace.align(["  a", "b", "c d"], ["a", "x", "cd"])
        #expect(steps == [.same(0, 0), .removed(1), .added(1), .same(2, 2)])
    }

    @Test(arguments: [
        // Reindented block around a real change.
        ("a\nb\nif x {\n  one\n  two\n}\nc\nd\ne\n", "a\nb\nif y {\n    one\n    two\n}\nc\nd\ne\n"),
        // Whitespace-only lines between two real changes far apart split the hunk.
        (HiddenWhitespaceTests.numberedLines(changing: []), HiddenWhitespaceTests.numberedLines(changing: [3, 27])),
        // Trailing spaces and tabs, plus an added blank line.
        ("x = 1\ny = 2\nz = 3\n", "x = 1 \n\ty = 2\n\nz = 4\n"),
    ])
    func matchesGitDiffIgnoringAllSpace(old: String, new: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "hidden-whitespace-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let oldFile = directory.appending(path: "old.txt"), newFile = directory.appending(path: "new.txt")
        try old.write(to: oldFile, atomically: true, encoding: .utf8)
        try new.write(to: newFile, atomically: true, encoding: .utf8)
        let full = try await gitDiff(oldFile, newFile, flags: [])
        let ignoring = try await gitDiff(oldFile, newFile, flags: ["-w"])
        #expect(withoutSections(HiddenWhitespace.filter(full)) == withoutSections(ignoring))
    }

    /// Thirty numbered lines; with changes, the listed lines are rewritten and the rest only indented.
    static func numberedLines(changing changed: Set<Int>) -> String {
        var lines: [String] = []
        for number in 1...30 {
            if changed.isEmpty { lines.append("line \(number)") }
            else { lines.append(changed.contains(number) ? "changed \(number)" : "  line \(number)") }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func gitDiff(_ old: URL, _ new: URL, flags: [String]) async throws -> String {
        try await Shell.runKeepingOutput(["git", "diff", "--no-index", "--no-color"] + flags + [old.path, new.path])
    }

    /// Git recomputes each hunk's function heading; the filter only keeps the first one.
    private func withoutSections(_ patch: String) -> String {
        patch.replacing(#/(?m)^(@@ [^@]+ @@).*$/#) { $0.1 }
    }
}
