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

    private func run(_ args: [String], session: String? = "s1", stdin: String = "", in directory: String? = nil, thread: String? = nil) async -> ToolResult {
        var environment = session.map { ["CLAUDE_CODE_SESSION_ID": $0] } ?? [:]
        environment["T3CODE_THREAD_ID"] = thread
        let tool = Tool(environment: environment, directory: directory ?? worktree.path, input: .text(stdin), database: db)
        return await tool.run(args)
    }

    private func decodeTrial(_ result: ToolResult) throws -> LocalTrial {
        try StateCoding.decoder().decode(LocalTrial.self, from: Data(result.output.utf8))
    }

    @Test func recordsTheT3ThreadOfTheCallingSessionOnly() async throws {
        let register = ["trial", "register", "--title", "T"]
        #expect(try decodeTrial(await run(register, thread: "mcp:a")).threadId == "mcp:a")
        #expect(try decodeTrial(await run(register + ["--session", "other"], thread: "mcp:a")).threadId == nil)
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
        // A stacked trial stays on its base until told otherwise.
        #expect(try decodeTrial(await run(["trial", "register", "--title", "T"])).baseRef == "origin/dev")
        #expect(try decodeTrial(await run(["trial", "update", trial.id, "--base", "gcamp/below"])).baseRef == "gcamp/below")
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

    @Test func notesStayBesideTheBody() async throws {
        let id = "myrepo-gcamp-fix"
        let first = try decodeTrial(await run(["trial", "register", "--title", "T", "--body", "B", "--notes-file", "-"], stdin: "After x"))
        #expect(first.notes == "After x" && first.body == "B")
        #expect(try decodeTrial(await run(["trial", "register", "--title", "T2"])).notes == "After x")
        #expect(try decodeTrial(await run(["trial", "update", id, "--notes", "Before y"])).notes == "Before y")
        #expect(try decodeTrial(await run(["trial", "register", "--json", "-"], stdin: #"{"notes": "Z"}"#)).notes == "Z")
        #expect(try decodeTrial(await run(["trial", "update", id, "--notes", ""])).notes == nil)
        #expect(await run(["trial", "update", id, "--notes", "a", "--notes-file", "-"]).status == 2)
    }

    @Test func updatesAndListsTrials() async throws {
        _ = await run(["trial", "register", "--title", "T"])
        let updated = try decodeTrial(await run(["trial", "update", "myrepo-gcamp-fix", "--body", "New body"]))
        #expect(updated.title == "T" && updated.body == "New body")
        let linked = try decodeTrial(await run(["trial", "update", "myrepo-gcamp-fix", "--draft-pr", "o/r#9"]))
        #expect(linked.draftPRNumber == 9 && linked.draftPRRepo == "o/r" && linked.body == "New body")
        #expect(await run(["trial", "update", "myrepo-gcamp-fix"]).status == 2)
        #expect(await run(["trial", "update", "nope", "--title", "X"]).status == 1)
        let listed = try StateCoding.decoder().decode([LocalTrial].self, from: Data(await run(["trial", "list", "--session", "s1", "--loose"]).output.utf8))
        #expect(listed.map(\.id) == ["myrepo-gcamp-fix"])
        #expect(await run(["trial", "list", "--session", "other"]).output.replacingOccurrences(of: "\n", with: "") == "[]")
    }

    @Test func setsEditsAndClearsAPriority() async throws {
        let id = "myrepo-gcamp-fix"
        #expect(try decodeTrial(await run(["trial", "register", "--title", "T", "--priority", "high"])).priority == .high)
        #expect(try decodeTrial(await run(["trial", "register", "--title", "T2"])).priority == .high)
        #expect(try decodeTrial(await run(["trial", "update", id, "--priority", "Critical"])).priority == .critical)
        #expect(try decodeTrial(await run(["trial", "update", id, "--title", "T3"])).priority == .critical)
        #expect(try decodeTrial(await run(["trial", "update", id, "--priority", "none"])).priority == nil)
        #expect(try decodeTrial(await run(["trial", "register", "--json", "-"], stdin: #"{"priority": "low"}"#)).priority == .low)
        let wrong = await run(["trial", "update", id, "--priority", "urgent"])
        #expect(wrong.status == 2 && wrong.error?.contains("critical, high, medium, low") == true)
        #expect(try TrialRecords.record(id, in: db)?.priority == .low)
    }

    @Test func deletesATrial() async throws {
        _ = await run(["trial", "register", "--title", "T"])
        let deleted = try decodeTrial(await run(["trial", "delete", "myrepo-gcamp-fix"]))
        #expect(deleted.id == "myrepo-gcamp-fix")
        #expect(try TrialRecords.all(in: db).isEmpty)
        #expect(await run(["trial", "delete", "myrepo-gcamp-fix"]).status == 1)
        #expect(await run(["trial", "delete"]).status == 2)
    }

    @Test func createsJoinsAndFindsProjects() async throws {
        let created = await run(["project", "create", "--name", "Bug hunt"])
        #expect(created.status == 0 && created.output.contains(#""notesPath" : ""#))
        #expect(created.output.contains(#""url" : "http://127.0.0.1:47817/project/bug-hunt""#))
        let registered = await run(["trial", "register", "--title", "T"])
        #expect(registered.output.contains(#""url" : "http://127.0.0.1:47817/trial/myrepo-gcamp-fix""#))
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

    @Test func leavesProjects() async throws {
        _ = await run(["project", "create", "--name", "Bug hunt"])
        _ = await run(["trial", "register", "--title", "T"])
        _ = await run(["project", "join", "bug-hunt", "--session", "s1", "none-placeholder", "--trial", "myrepo-gcamp-fix", "--pr", "o/r#1"])
        let left = await run(["project", "leave", "bug-hunt", "--session", "none-placeholder", "--trial", "myrepo-gcamp-fix", "--pr", "O/R#1"])
        let project = try StateCoding.decoder().decode(Project.self, from: Data(left.output.utf8))
        #expect(project.sessionIds == ["s1"] && project.trialIds.isEmpty && project.pullRequests.isEmpty)
        #expect(project.detached == ["myrepo-gcamp-fix", "o/r#1"])
        #expect(try TrialRecords.record("myrepo-gcamp-fix", in: db)?.projectId == nil)
        #expect(await run(["project", "leave", "bug-hunt", "--pr", "o/r#9"]).status == 0)
        let session = try StateCoding.decoder().decode(Project.self, from: Data(await run(["project", "leave", "bug-hunt"]).output.utf8))
        #expect(session.sessionIds.isEmpty)
        #expect(await run(["project", "leave", "bug-hunt"], session: nil).status == 2)
        #expect(await run(["project", "leave", "nope", "--session", "x"]).status == 1)
    }

    @Test func groupsReviewsInsideOneProject() async throws {
        func add(_ id: String, session: String? = nil) throws {
            try TrialRecords.save(LocalTrial(
                id: id, repoPath: "/r", worktreePath: "/w", branch: id, baseRef: "origin/main", title: id, body: "",
                sessionId: session, createdAt: TestDatabase.date), in: db)
        }
        for id in ["a", "b", "c"] { try add(id) }
        try add("d", session: "s9")
        for name in ["One", "Two"] { _ = await run(["project", "create", "--name", name]) }
        _ = await run(["project", "join", "one", "--session", "s9", "--trial", "a", "--pr", "o/r#1"])
        _ = await run(["project", "join", "two", "--session", "s8", "--trial", "b"])

        let across = await run(["group", "create", "--name", "Ship", "--trial", "a", "b"])
        #expect(across.status == 1 && across.error?.contains("one, two") == true)
        #expect(await run(["group", "create", "--name", "Ship", "--trial", "a", "a"]).status == 1)
        #expect(await run(["group", "create", "--name", "Ship", "--trial", "a", "nope", "--project", "two"]).status == 1)
        #expect(await run(["group", "create", "--trial", "a", "b"]).status == 2)
        #expect(try ReviewGroups.all(in: db).isEmpty && TrialRecords.record("a", in: db)?.projectId == "one")

        // `d` is in One through its session, and still leaves it.
        let created = await run(["group", "create", "--name", "Ship", "--trial", "a", "b", "d", "--pr", "O/R#1", "--project", "two"])
        #expect(created.status == 0)
        let group = try #require(try ReviewGroups.all(in: db).first)
        #expect(group.name == "Ship" && group.members == ["a", "b", "d", "o/r#1"])
        let projects = try ProjectRecords.all(in: db)
        for id in ["a", "b", "d"] { #expect(try projects.holding(#require(try TrialRecords.record(id, in: db)))?.id == "two") }
        #expect(projects.filter { $0.pullRequests.contains("o/r#1") }.map(\.id) == ["two"])

        #expect(await run(["group", "create", "--name", "Other", "--trial", "a", "c"]).error?.contains("Ship") == true)
        #expect(await run(["group", "list"]).output.contains(group.id.uuidString))
        #expect(await run(["group", "delete", group.id.uuidString.lowercased()]).status == 0)
        #expect(await run(["group", "delete", group.id.uuidString]).status == 1)
        #expect(try TrialRecords.record("a", in: db)?.projectId == "two")
    }

    @Test func addsReviewsToAGroup() async throws {
        for id in ["a", "b", "c", "d", "elsewhere", "loose", "x", "y"] {
            try TrialRecords.save(LocalTrial(
                id: id, repoPath: "/r", worktreePath: "/w", branch: id, baseRef: "origin/main", title: id, body: "",
                createdAt: TestDatabase.date), in: db)
        }
        for name in ["One", "Two"] { _ = await run(["project", "create", "--name", name]) }
        _ = await run(["project", "join", "one", "--trial", "a", "b", "c", "d", "x", "y", "--pr", "o/r#1"], session: nil)
        _ = await run(["project", "join", "two", "--trial", "elsewhere", "--pr", "o/r#2"], session: nil)
        _ = await run(["group", "create", "--name", "Ship", "--trial", "b", "a"])
        _ = await run(["group", "create", "--name", "Other", "--trial", "x", "y"])
        let before = try ReviewGroups.all(in: db)
        let id = before[0].id.uuidString

        // Each refusal names a valid review first, which must not get in.
        let across = await run(["group", "add", id, "--trial", "c", "elsewhere"])
        #expect(across.status == 1 && across.error?.contains("one, two") == true && across.error?.contains("--project") == false)
        #expect(await run(["group", "add", id, "--trial", "c", "--pr", "o/r#2"]).error?.contains("one, two") == true)
        #expect(await run(["group", "add", id, "--trial", "c", "loose"]).error?.contains("no project, one") == true)
        let taken = await run(["group", "add", id, "--trial", "c", "x"])
        #expect(taken.status == 1 && taken.error?.contains("Other") == true)
        #expect(await run(["group", "add", id, "--trial", "c", "nope"]).status == 1)
        #expect(await run(["group", "add", id, "--trial", "c", "--pr", "nope"]).status == 1)
        #expect(await run(["group", "add", UUID().uuidString, "--trial", "c"]).error?.contains("No group") == true)
        #expect(await run(["group", "add", id]).status == 2)
        #expect(await run(["group", "add", "--trial", "c"]).status == 2)
        #expect(try ReviewGroups.all(in: db) == before)

        let added = await run(["group", "add", id.lowercased(), "--trial", "d", "a", "c", "--pr", "O/R#1"])
        #expect(added.status == 0, "\(added.error ?? "")")
        let group = ReviewGroup(id: before[0].id, name: "Ship", members: ["b", "a", "d", "c", "o/r#1"])
        #expect(try StateCoding.decoder().decode(ReviewGroup.self, from: Data(added.output.utf8)) == group)
        #expect(try ReviewGroups.all(in: db) == [group, before[1]])

        let again = await run(["group", "add", id, "--trial", "c", "d", "--pr", "o/r#1"])
        #expect(again.status == 0 && again.output == added.output)
        #expect(try ReviewGroups.all(in: db) == [group, before[1]])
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

    @Test func snoozesUntilAPullRequestOrADate() async throws {
        try await Shell.run(["git", "remote", "add", "origin", "git@github.com:Acme/myrepo.git"], in: repo.path)
        _ = await run(["trial", "register", "--title", "T"])
        let id = "myrepo-gcamp-fix"
        let result = await run(["trial", "snooze", id, "--until-pr", "actions#12", "--note", " after the shared workflow "])
        #expect(result.status == 0, "\(result.error ?? "")")
        #expect(result.output.contains(#""Acme/actions#12""#) && result.output.contains(#""note" : "after the shared workflow""#))
        #expect(try SnoozeRecords.record(id, in: db)?.blockers == [PullRequestRef(repo: "Acme/actions", number: 12)])
        #expect(await run(["trial", "snooze", id, "--until-pr", "actions#12, infra#3", "--until-pr", "#4"]).status == 0)
        #expect(try SnoozeRecords.record(id, in: db)?.blockers.map(\.description)
            == ["Acme/actions#12", "Acme/infra#3", "Acme/myrepo#4"])

        #expect(await run(["trial", "snooze", id, "--until", "2999-01-02T09:00"]).status == 0)
        #expect(try SnoozeRecords.record(id, in: db)?.blockers == [])
        #expect(await run(["trial", "snooze", id, "--until", "2001-01-01T09:00:00Z"]).status == 2)
        #expect(await run(["trial", "snooze", id]).status == 2)
        #expect(await run(["trial", "snooze", id, "--until-pr", "o/r#1", "--until", "2999-01-01T00:00:00Z"]).status == 2)
        #expect(await run(["trial", "snooze", id, "--until-pr", "nope"]).status == 2)
        #expect(await run(["trial", "snooze", "nope", "--until-pr", "o/r#1"]).status == 1)

        let unsnoozed = await run(["trial", "unsnooze", id])
        #expect(unsnoozed.status == 0 && unsnoozed.output.contains(#""snoozed" : false"#))
        #expect(try SnoozeRecords.record(id, in: db) == nil)
        #expect(await run(["trial", "unsnooze", "nope"]).status == 1)
    }

    @Test func snoozesAPublishedPullRequest() async throws {
        try await Shell.run(["git", "remote", "add", "origin", "https://github.com/Acme/myrepo.git"], in: repo.path)
        let result = await run(["pr", "snooze", "#16314", "--until-pr", "#16438,other#2", "--note", "after the test fix"])
        #expect(result.status == 0, "\(result.error ?? "")")
        #expect(result.output.contains(#""pullRequest" : "Acme/myrepo#16314""#))
        let record = try #require(try SnoozeRecords.record("acme/myrepo#16314", in: db))
        #expect(record.blockers.map(\.description) == ["Acme/myrepo#16438", "Acme/other#2"] && record.note == "after the test fix")
        #expect(await run(["pr", "snooze", "o/r#1", "--until-pr", "o/r#1"]).status == 2)
        #expect(await run(["pr", "snooze", "nope", "--until-pr", "o/r#1"]).status == 2)
        #expect(await run(["pr", "unsnooze", "https://github.com/Acme/myrepo/pull/16314"]).status == 0)
        #expect(try SnoozeRecords.record("acme/myrepo#16314", in: db) == nil)
    }

    @Test func snoozesUntilAnotherTrialMerges() async throws {
        _ = await run(["trial", "register", "--title", "T"])
        let id = "myrepo-gcamp-fix"
        try TrialRecords.save(LocalTrial(id: "actions-shared", repoPath: "/x", worktreePath: "/x", branch: "shared", baseRef: "origin/main",
                                         title: "S", body: "", createdAt: .now), in: db)
        let result = await run(["trial", "snooze", id, "--until-trial", "actions-shared"])
        #expect(result.status == 0 && result.output.contains(#""untilTrial" : "actions-shared""#), "\(result.error ?? "")")
        #expect(await run(["trial", "snooze", id, "--until-trial", id]).status == 2)
        #expect(await run(["trial", "snooze", id, "--until-trial", "gone"]).status == 1)

        // Publishing the blocker moves the snooze to its PR.
        #expect(try SnoozeRecords.trialPublished("actions-shared", as: PullRequestRef(repo: "Acme/actions", number: 9), in: db) == 1)
        let moved = try #require(try SnoozeRecords.record(id, in: db))
        #expect(moved.blockers == [PullRequestRef(repo: "Acme/actions", number: 9)] && moved.blockerTrial == nil)

        // A blocker that already mirrors a draft waits on that PR from the start.
        var drafted = try #require(try TrialRecords.record("actions-shared", in: db))
        drafted.draftPRNumber = 4
        drafted.draftPRRepo = "Acme/actions"
        try TrialRecords.save(drafted, in: db)
        #expect(await run(["trial", "snooze", id, "--until-trial", "actions-shared"]).output.contains(#""Acme/actions#4""#))
    }

    @Test func summarizesWaits() async throws {
        try Telemetry.record(
            WaitRecord(surface: .diff, subject: "o/r#1", startedAt: .now, seconds: 2, outcome: .loaded, source: nil), in: db)
        let result = await run(["waits", "--days", "1"])
        #expect(result.status == 0)
        #expect(result.output.contains(#""surface" : "diff""#))
        #expect(await run(["waits", "--days", "0"]).status == 2)
    }

    @Test func readsGitHubRemotes() {
        #expect(GitHubRemote.repo(fromURL: "git@github.com:Acme/actions.git") == "Acme/actions")
        #expect(GitHubRemote.repo(fromURL: "https://github.com/Acme/actions") == "Acme/actions")
        #expect(GitHubRemote.repo(fromURL: "https://gitlab.com/a/b.git") == nil)
    }

    @Test func printsHelp() async {
        #expect(await run(["--help"]).output.hasPrefix("lgtm: registers"))
        #expect(await run(["reply", "--help"]).output.hasPrefix("Usage: lgtm reply"))
        #expect(await run(["trial", "register", "-h"]).output.hasPrefix("Usage: lgtm trial register"))
        #expect(await run(["trial", "snooze", "--help"]).output.hasPrefix("Usage: lgtm trial snooze"))
        #expect(await run(["group", "create", "--help"]).output.hasPrefix("Usage: lgtm group create"))
        #expect(await run(["group", "add", "--help"]).output.hasPrefix("Usage: lgtm group add"))
        #expect(await run(["waits", "--help"]).output.hasPrefix("Usage: lgtm waits"))
        #expect(await run(["frob"]).status == 2)
    }
}
