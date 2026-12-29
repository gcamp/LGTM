import Foundation
import Testing
@testable import LGTMApp
@testable import LGTMCore

struct PublishCleanupTests {
    private func branch(_ name: String, _ number: Int? = nil) -> NamedBranch {
        NamedBranch(branch: name, pullRequest: number.map { PullRequestRef(repo: "Acme/widgets", number: $0) })
    }

    private func material(diff: String = "+a", names: [NamedBranch] = []) -> PublishMaterial {
        PublishMaterial(
            repo: "acme/Widgets", branch: "me/fix", tip: "abc", title: "Fix it", body: "Body", commits: "c1\nFix it", diff: diff, names: names)
    }

    private func cleanup(mentions: [String], message: String, code: [String] = []) -> PublishCleanup {
        PublishCleanup(
            material: material(),
            answer: .init(title: " ", body: "Clean", commitMentions: mentions, commitMessage: message, codeMentions: code))
    }

    @Test func findsTheBranchesATextNames() {
        let known = [
            branch("me/sec-option-depth", 4), branch("me/sec-rti-depth"), branch("me/fix-tiles"), branch("me/unrelated-work"),
            branch("me/sec-own-branch"), branch("you/single"),
        ]
        let text = "Shares commits with `option-depth`. After me/sec-rti-depth and Fix-Tiles. single own-branch"
        #expect(NamedBranch.mentioned(in: text, by: "me/sec-own-branch", among: known + known) == Array(known[0...2]))
        // A short tail is too common to mean a branch.
        #expect(NamedBranch.mentioned(in: "the is-ok flag", by: "me/x", among: [branch("me/check-is-ok")]).isEmpty)
    }

    @Test func thePromptGivesEachNameItsReference() {
        let elsewhere = NamedBranch(branch: "me/server", pullRequest: PullRequestRef(repo: "Acme/server", number: 9))
        let prompt = material(names: [branch("me/one", 4), branch("me/two"), elsewhere]).prompt
        #expect(prompt.contains("- `me/one` is #4\n- `me/two` isn't published\n- `me/server` is Acme/server#9"))
        #expect(prompt.contains("# Diff\n\n+a") && material().prompt.contains("# Known names\n\nNone."))
        let long = material(diff: String(repeating: "é", count: PublishMaterial.diffLimit)).prompt
        #expect(long.contains("# Diff (its start)") && long.utf8.count < PublishMaterial.diffLimit + 1_000)
    }

    @Test func aBranchIsSquashedOnlyForWhatItsCommitsSay() {
        #expect(cleanup(mentions: [], message: "Unasked").squashMessage == nil)
        #expect(cleanup(mentions: [], message: "Unasked").commitWarning == nil)
        let dirty = cleanup(mentions: ["needs me/two"], message: "Fix it\n", code: ["a.swift: // see me/two"])
        #expect(dirty.squashMessage == "Fix it" && dirty.commitWarning?.hasSuffix("• needs me/two") == true)
        #expect(dirty.codeWarning?.contains("a.swift: // see me/two") == true)
        // Never publishes without a title.
        #expect(dirty.title == "Fix it" && dirty.body == "Clean")
        var same = dirty
        same.material.body = "Clean\n"
        #expect(same.body == "Clean\n")
    }

    @Test func readsClaudesAnswerOrItsError() throws {
        let output = #"{"result":"","structured_output":{"title":"T","body":"B","commitMentions":[],"commitMessage":"","codeMentions":[]}}"#
        #expect(try ClaudePrompt<PublishCleanup.Answer>.answer(in: output).title == "T")
        for (output, message) in [(#"{"is_error":true,"result":"Not logged in"}"#, "Not logged in"), ("oops", "Claude's answer wasn't readable.")] {
            let error = #expect(throws: ClaudePromptError.self) { try ClaudePrompt<PublishCleanup.Answer>.answer(in: output) }
            #expect(error?.description == message)
        }
    }

    @Test @MainActor func theNoticeOffersPublishAsIsOnlyWhenNothingWasCleaned() {
        #expect(PublishNotice(.init()) == nil)
        let stopped = PublishNotice(.init(problems: ["T: no"], uncleaned: [.trial("t")]))
        #expect(stopped?.message == "Nothing was published.\n\nT: no" && stopped?.uncleaned == [.trial("t")])
        #expect(PublishNotice(.init(problems: ["T: no push"]))?.title == "Not Published")
    }
}

/// Squashes in a throwaway repo with a bare origin.
struct BranchSquashTests {
    private let folder: URL
    private var repo: String { folder.appendingPathComponent("repo").path }

    init() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("lgtm-squash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await Shell.run(["git", "init", "-q", "--bare", "origin.git"], in: folder.path)
        try await Shell.run(["git", "init", "-q", "-b", "main", "repo"], in: folder.path)
        for (key, value) in [("user.name", "t"), ("user.email", "t@t"), ("commit.gpgsign", "false")] { try await git("config", key, value) }
        try await commit("base")
        try await git("remote", "add", "origin", "../origin.git")
        try await git("push", "-q", "origin", "main")
        try await git("switch", "-q", "-c", "me/fix")
        try await commit("one", says: "needs me/other")
        try await git("switch", "-q", "main")
        try await commit("newer")
        try await git("push", "-q", "origin", "main")
        try await git("switch", "-q", "me/fix")
        try await git("merge", "-q", "--no-edit", "main")
        try await commit("two")
    }

    @discardableResult
    private func git(_ arguments: String...) async throws -> String {
        try await Shell.run(["git"] + arguments, in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func commit(_ file: String, says message: String? = nil) async throws {
        try Data(file.utf8).write(to: URL(fileURLWithPath: repo).appendingPathComponent(file))
        try await git("add", file)
        try await git("commit", "-qm", message ?? file)
    }

    private func squash(from tip: String) async throws -> String? {
        try await BranchSquash.squash("me/fix", from: tip, onto: "origin/main", message: "Fix it\n\nWhy.", in: repo)
    }

    @Test func leavesOneCommitOfTheSameCode() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        // Work in progress in the checkout survives.
        try Data("edited".utf8).write(to: URL(fileURLWithPath: repo).appendingPathComponent("one"))
        let tip = try await BranchSquash.tip(of: "me/fix", in: repo)
        let squashed = try #require(try await squash(from: tip))
        #expect(try await git("rev-parse", "HEAD") == squashed)
        #expect(try await git("log", "--format=%B", "origin/main..me/fix") == "Fix it\n\nWhy.")
        #expect(try await git("rev-parse", "HEAD~1") == git("rev-parse", "origin/main"))
        #expect(try await git("diff", tip, squashed).isEmpty)
        #expect(try await git("status", "--porcelain") == "M one")
        #expect(try await git("for-each-ref", "--format=%(objectname)", "refs/lgtm/squashed") == tip)
    }

    @Test func leavesABranchOthersMayHaveAlone() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let tip = try await BranchSquash.tip(of: "me/fix", in: repo)
        try await git("branch", "me/on-top")
        #expect(try await squash(from: tip) == nil)
        try await git("branch", "-D", "me/on-top")
        // Pushed from elsewhere: nothing here shows it but origin itself.
        try await git("push", "-q", "../origin.git", "me/fix")
        #expect(try await squash(from: tip) == nil)
        #expect(try await BranchSquash.tip(of: "me/fix", in: repo) == tip)
    }

    @Test func refusesABranchThatMoved() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let old = try await BranchSquash.tip(of: "me/fix", in: repo)
        try await commit("three")
        let tip = try await BranchSquash.tip(of: "me/fix", in: repo)
        // `old` is still in the branch, so it can't be moved to a commit without the new work.
        await #expect(throws: Shell.Failure.self) { try await squash(from: old) }
        #expect(try await BranchSquash.tip(of: "me/fix", in: repo) == tip)
    }
}
