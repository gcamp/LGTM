import Foundation
import Testing
@testable import LGTMCore
@testable import lgtm

struct ArgumentTests {
    @Test func readsOptionsListsAndSwitches() throws {
        let arguments = try Arguments(
            ["id", "--title", "T", "--body-file=-", "--commit", "a", "b", "--overall", "--commit", "c"], command: "x",
            options: ["title", "body-file"], lists: ["commit"], switches: ["overall"])
        #expect(arguments.positional == ["id"])
        #expect(arguments.value("title") == "T" && arguments.value("body-file") == "-")
        #expect(arguments.list("commit") == ["a", "b", "c"] && arguments.list("trial") == nil)
        #expect(arguments.isSet("overall"))
    }

    @Test func rejectsUnknownOptionsAndMissingValues() {
        #expect(throws: UsageError("Unknown option --nope for `lgtm x`")) { try Arguments(["--nope"], command: "x") }
        #expect(throws: UsageError("--title needs a value")) { try Arguments(["--title"], command: "x", options: ["title"]) }
        #expect(throws: UsageError("--title needs a value")) {
            try Arguments(["--title", "--body", "b"], command: "x", options: ["title", "body"])
        }
        #expect(throws: UsageError("--overall takes no value")) { try Arguments(["--overall=1"], command: "x", switches: ["overall"]) }
    }

    @Test func parsesDraftsAndSuggestions() throws {
        #expect(try Tool.draftPR("12") == (12, nil))
        #expect(try Tool.draftPR("Acme/infra#12") == (12, "Acme/infra"))
        #expect(throws: UsageError.self) { try Tool.draftPR("infra") }
        #expect(try Tool.suggestedReviewer("alice: Wrote most of RealTime/") == SuggestedReviewer(login: "alice", reason: "Wrote most of RealTime/"))
        #expect(try Tool.suggestedReviewer("org/team") == SuggestedReviewer(login: "org/team"))
    }
}

/// Runs `lgtm` against a temporary database, from a throwaway git repo with a worktree on a branch.
struct ToolTests {
    let db: Database
    let repo: URL
    let worktree: URL

    init() async throws {
        db = try TestDatabase.make()
        // git prints real paths: /private/var/folders, not /var/folders.
        let temporary = URL(fileURLWithPath: db.path).deletingLastPathComponent().path
        let folder = URL(fileURLWithPath: realpath(temporary, nil).map { String(cString: $0) } ?? temporary)
        repo = folder.appendingPathComponent("myrepo")
        worktree = folder.appendingPathComponent("wt")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let path = repo.path
        try await Shell.run(["git", "init", "-q", "-b", "main"], in: path)
        try await Shell.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "commit", "-q", "--allow-empty", "-m", "init"], in: path)
        try await Shell.run(["git", "worktree", "add", "-q", "-b", "gcamp/fix", worktree.path], in: path)
    }

    private func run(_ args: [String], session: String? = "s1", stdin: String = "", in directory: String? = nil) async -> ToolResult {
        let environment = session.map { ["CLAUDE_CODE_SESSION_ID": $0] } ?? [:]
        let tool = Tool(environment: environment, directory: directory ?? worktree.path, input: .text(stdin), database: db)
        return await tool.run(args)
    }

    private func decodeTrial(_ result: ToolResult) throws -> LocalTrial {
        try StateCoding.decoder().decode(LocalTrial.self, from: Data(result.output.utf8))
    }

    @Test func registersTheCheckedOutBranchIdempotently() async throws {
        let first = await run(["trial", "register", "--title", "Fix it", "--body-file", "-", "--suggest", "bob: Owns it", "--draft-pr", "o/r#5"], stdin: "Body\n")
        #expect(first.status == 0, "\(first.error ?? "")")
        var trial = try decodeTrial(first)
        #expect(trial.id == "myrepo-gcamp-fix" && trial.branch == "gcamp/fix" && trial.baseRef == "origin/main")
        #expect(trial.repoPath == repo.path && trial.worktreePath == worktree.path, "\(trial.repoPath) \(trial.worktreePath)")
        #expect(trial.body == "Body\n" && trial.sessionId == "s1" && trial.draftPRNumber == 5 && trial.draftPRRepo == "o/r")
        #expect(trial.suggestedReviewers == [SuggestedReviewer(login: "bob", reason: "Owns it")])

        trial.reviewedHead = "abc"
        trial.reviewers = ["alice"]
        try TrialRecords.save(trial, in: db)
        let again = try decodeTrial(await run(["trial", "register", "--title", "Fix it better", "--base", "origin/dev"]))
        #expect(again.title == "Fix it better" && again.body == "Body\n" && again.baseRef == "origin/dev")
        #expect(again.createdAt == trial.createdAt && again.reviewedHead == "abc" && again.reviewers == ["alice"])
    }

    @Test func registrationJoinsTheSessionsProject() async throws {
        try ProjectRecords.create(name: "Hunt", sessionIds: ["s1"], in: db)
        let trial = try decodeTrial(await run(["trial", "register", "--json", "-"], stdin: #"{"title": "T", "draftPR": 3}"#))
        #expect(trial.projectId == "hunt" && trial.draftPRNumber == 3)
        #expect(try ProjectRecords.record("hunt", in: db)?.trialIds == [trial.id])
    }

    @Test func registrationFollowsAPullRequestsProject() async throws {
        try ProjectRecords.create(name: "Hunt", in: db)
        try ProjectRecords.join("hunt", pullRequests: ["o/r#1"], in: db)
        let trial = try decodeTrial(await run(["trial", "register", "--title", "T", "--follows", "O/R#1"], session: nil))
        #expect(trial.projectId == "hunt")
    }

    @Test func aNewTrialWithoutATitleFails() async {
        let result = await run(["trial", "register"])
        #expect(result.status == 1 && result.error == "myrepo-gcamp-fix is a new trial, so it needs a --title.")
        let outside = await run(["trial", "register", "--title", "T"], in: "/")
        #expect(outside.status == 2 && outside.error?.contains("isn't a usable git checkout") == true)
    }

    @Test func updatesAndListsTrials() async throws {
        _ = await run(["trial", "register", "--title", "T"])
        let updated = try decodeTrial(await run(["trial", "update", "myrepo-gcamp-fix", "--body", "New body"]))
        #expect(updated.title == "T" && updated.body == "New body")
        #expect(await run(["trial", "update", "myrepo-gcamp-fix"]).status == 2)
        #expect(await run(["trial", "update", "nope", "--title", "X"]).status == 1)
        let listed = try StateCoding.decoder().decode([LocalTrial].self, from: Data(await run(["trial", "list", "--session", "s1", "--loose"]).output.utf8))
        #expect(listed.map(\.id) == ["myrepo-gcamp-fix"])
        #expect(await run(["trial", "list", "--session", "other"]).output.replacingOccurrences(of: "\n", with: "") == "[]")
    }

    @Test func createsJoinsAndFindsProjects() async throws {
        let created = await run(["project", "create", "--name", "Bug hunt"])
        #expect(created.status == 0 && created.output.contains(#""notesPath" : ""#))
        _ = await run(["trial", "register", "--title", "T"])
        let joined = await run(["project", "join", "bug-hunt", "--trial", "myrepo-gcamp-fix", "--pr", "o/r#1", "O/R#2"])
        let project = try StateCoding.decoder().decode(Project.self, from: Data(joined.output.utf8))
        #expect(project.sessionIds == ["s1"] && project.trialIds == ["myrepo-gcamp-fix"] && project.pullRequests == ["o/r#1", "o/r#2"])
        #expect(await run(["project", "find"]).output.contains(#""id" : "bug-hunt""#))
        #expect(await run(["project", "find", "--pr", "o/r#2"], session: nil).output.contains(#""id" : "bug-hunt""#))
        #expect(await run(["project", "find", "--session", "nobody"]).output == "null")
        #expect(await run(["project", "notes", "bug-hunt"]).output == ProjectRecords.notesURL("bug-hunt", in: db).path)
        #expect(await run(["project", "create", "--name", "X", "--id", "bug-hunt"]).status == 1)
        #expect(await run(["project", "join", "nope"]).status == 1)
    }

    @Test func repliesToAReviewComment() async throws {
        try TestDatabase.addReview("trial_myrepo-gcamp-fix", commentIds: ["c1"], in: db)
        let result = await run(["reply", "trial_myrepo-gcamp-fix", "--comment", "c1", "--body-file", "-", "--commit", "abc", "def"], stdin: "Because.\n")
        #expect(result.status == 0, "\(result.error ?? "")")
        #expect(try ReplyRecords.all(in: db).map(\.commits) == [["abc", "def"]])
        #expect(await run(["reply", "trial_myrepo-gcamp-fix", "--overall", "--body", "Done."]).status == 0)
        #expect(await run(["reply", "trial_myrepo-gcamp-fix", "--body", "Done."]).status == 2)
        #expect(await run(["reply", "trial_myrepo-gcamp-fix", "--comment", "c1", "--overall", "--body", "x"]).status == 2)
        let unknown = await run(["reply", "trial_myrepo-gcamp-fix", "--comment", "c4", "--body", "x"])
        #expect(unknown.status == 1 && unknown.error == "The review has no comment c4 (it has c1).")
    }

    @Test func printsHelp() async {
        #expect(await run(["--help"]).output.hasPrefix("lgtm: registers"))
        #expect(await run(["reply", "--help"]).output.hasPrefix("Usage: lgtm reply"))
        #expect(await run(["trial", "register", "-h"]).output.hasPrefix("Usage: lgtm trial register"))
        #expect(await run(["frob"]).status == 2)
    }
}
