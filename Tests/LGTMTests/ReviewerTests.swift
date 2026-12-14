import Foundation
import Testing
@testable import LGTMApp

struct ReviewerSuggestionTests {
    private func candidate(_ login: String, _ source: ReviewerCandidate.Source, name: String? = nil, avatar: String? = nil) -> ReviewerCandidate {
        ReviewerCandidate(login: login, name: name, avatarURL: avatar, reason: "\(source)", source: source)
    }

    @Test func claudeComesFirstAndEachLoginOnce() {
        let merged = ReviewerSuggestions.merge(
            [
                [candidate("alice", .claude)],
                [candidate("bob", .github), candidate("Alice", .github, name: "Alice A", avatar: "a.png")],
                [candidate("carol", .maintainer), candidate("bob", .maintainer)],
                [candidate("dave", .search)],
            ],
            excluding: [])
        #expect(merged.map(\.login) == ["alice", "bob", "carol", "dave"])
        #expect(merged[0].reason == "claude")
        #expect(merged[0].name == "Alice A")
        #expect(merged[0].avatarURL == "a.png")
        #expect(merged[1].reason == "github")
    }

    @Test func authorViewerListedReviewersAndBotsAreLeftOut() {
        let merged = ReviewerSuggestions.merge(
            [[candidate("Gcamp", .claude), candidate("renovate[bot]", .github), candidate("quinn", .github), candidate("dana", .maintainer)]],
            excluding: ["gcamp", "QuinN"])
        #expect(merged.map(\.login) == ["dana"])
    }

    @Test func queryFiltersSuggestionsButNotSearchHits() {
        let merged = ReviewerSuggestions.merge(
            [[candidate("alice", .claude, name: "Alice Jung"), candidate("bob", .github)], [candidate("Acme/android", .search)]],
            excluding: [], query: "jung")
        #expect(merged.map(\.login) == ["alice", "Acme/android"])
    }

    @Test func maintainersRankRecentCommitsHigherAndNameTheirArea() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let year = 365.0 * 86_400
        let commits = [
            ReviewerClient.FileCommit(path: "lib/RealTime/A.cpp", login: "old", isBot: false, date: now.addingTimeInterval(-5 * year)),
            ReviewerClient.FileCommit(path: "lib/RealTime/A.cpp", login: "old", isBot: false, date: now.addingTimeInterval(-5 * year)),
            ReviewerClient.FileCommit(path: "lib/RealTime/A.cpp", login: "recent", isBot: false, date: now),
            ReviewerClient.FileCommit(path: "lib/RealTime/Feeds/B.cpp", login: "recent", isBot: false, date: now),
            ReviewerClient.FileCommit(path: "lib/RealTime/A.cpp", login: "dependabot[bot]", isBot: true, date: now),
            ReviewerClient.FileCommit(path: "lib/RealTime/A.cpp", login: "me", isBot: false, date: now),
        ]
        let ranked = ReviewerClient.rankMaintainers(commits, excluding: ["ME"], now: now)
        #expect(ranked.map(\.login) == ["recent", "old"])
        #expect(ranked[0].reason == "Maintains lib/RealTime/")
        #expect(ranked[0].source == .maintainer)
        #expect(ReviewerClient.area(of: ["README.md": 1]) == "README.md")
        #expect(ReviewerClient.area(of: ["a/b/c/d/x.swift": 1]) == "c/d/")
    }

    @Test func gitHubSuggestionsDecodeWithTheirReasons() throws {
        let json = """
            {"data": {"viewer": {"login": "gcamp"}, "repository": {"pullRequest": {"author": {"login": "gcamp"},
              "suggestedReviewers": [
                {"isAuthor": true, "isCommenter": false, "reviewer": {"login": "dana", "name": "Dana Lee", "avatarUrl": "l.png"}},
                {"isAuthor": false, "isCommenter": true, "reviewer": {"login": "erin", "name": null, "avatarUrl": null}}],
              "files": {"nodes": [{"path": "a.cpp", "additions": 3, "deletions": 40}]}}}}}
            """
        let suggestions = try ReviewerClient.parseSuggestions(Data(json.utf8))
        #expect(suggestions.viewer == "gcamp")
        #expect(suggestions.suggested.map(\.reason) == ["Wrote code this PR changes", "Commented on this PR"])
        #expect(suggestions.files == [ReviewerClient.ChangedFile(path: "a.cpp", changes: 43)])
    }
}

struct ReviewerRosterTests {
    private let alice = GitHubActor(login: "alice", isBot: false)
    private let bob = GitHubActor(login: "bob", isBot: false)

    private var github: [ReviewerVerdict] {
        [ReviewerVerdict(reviewer: alice, verdict: "REQUESTED"), ReviewerVerdict(reviewer: bob, verdict: "APPROVED")]
    }

    @Test func gitHubStatesMapToRequestedAndReviewed() {
        let entries = ReviewerRoster.entries(github: github, held: [], changes: [])
        #expect(entries.map(\.status) == [.requested, .reviewed("APPROVED")])
        #expect(entries[0].canRemove && !entries[0].canRerequest)
        #expect(!entries[1].canRemove && entries[1].canRerequest)
    }

    @Test func heldPicksFollowAndSkipAnyoneGitHubLists() {
        let entries = ReviewerRoster.entries(github: github, held: ["Alice", "carol", "org/team"], changes: [])
        #expect(entries.map(\.actor.login) == ["alice", "bob", "carol", "org/team"])
        #expect(entries[2].status == .held && entries[2].canRemove)
        #expect(entries[2].actor.avatarURL == "https://github.com/carol.png?size=48")
        #expect(entries[3].isTeam && entries[3].actor.avatarURL == nil)
    }

    @Test func inFlightChangesShowAtOnce() {
        let carol = GitHubActor(login: "carol", isBot: false)
        let entries = ReviewerRoster.entries(
            github: github, held: [], changes: [.add(carol), .remove("alice"), .rerequest("bob")])
        #expect(entries.map(\.actor.login) == ["bob", "carol"])
        #expect(entries.allSatisfy { $0.status == .requested && $0.isPending })
        #expect(!entries[0].canRemove && !entries[0].canRerequest)
    }

    @Test func botsAndTeamsCannotBeReRequested() {
        let bot = GitHubActor(login: "github-actions", isBot: true)
        let team = GitHubActor(login: "org/infra", isBot: false)
        let entries = ReviewerRoster.entries(
            github: [ReviewerVerdict(reviewer: bot, verdict: "COMMENTED"), ReviewerVerdict(reviewer: team, verdict: "COMMENTED")],
            held: [], changes: [])
        #expect(entries.allSatisfy { !$0.canRerequest })
    }

    @Test func draftsAndTrialsHoldPicksAndReadyPRsRequestThem() {
        let info = PullRequestInfo(
            repo: "o/r", number: 7, url: URL(string: "https://github.com/o/r/pull/7")!, headRefName: "b", headRefOid: "x",
            baseRefName: "main", isDraft: true)
        let context = ReviewContext(
            target: .pullRequest(repo: "o/r", number: 7), title: "", body: "", branch: "b", baseRef: "origin/main", repoPath: nil,
            workingDirectory: nil, sessionId: nil, reviewedHead: nil, pullRequest: info, trial: nil)
        let ref = PullRequestRef(repo: "o/r", number: 7)
        #expect(ReviewerDestination.resolve(context, isDraft: nil) == .draft(ref))
        #expect(ReviewerDestination.resolve(context, isDraft: false) == .pullRequest(ref))
        #expect(ReviewerDestination.draft(ref).holdsReviewers && !ReviewerDestination.pullRequest(ref).holdsReviewers)
    }
}

/// What a stubbed `gh` saw: each call's arguments, and whether two ever ran at once.
private actor CommandLog {
    var calls: [[String]] = []
    var running = 0
    var overlapped = false

    func run(_ args: [String]) async throws {
        running += 1
        if running > 1 { overlapped = true }
        calls.append(args)
        try await Task.sleep(for: .milliseconds(30))
        running -= 1
    }
}

@MainActor
struct ReviewerQueueTests {
    @Test func quickAddsRunOneAtATimeAndEachLoginOnce() async {
        let model = ReviewersModel()
        let log = CommandLog()
        model.runCommand = { try await log.run($0) }
        let ref = PullRequestRef(repo: "o/r", number: 7)
        await withTaskGroup(of: Void.self) { group in
            for login in ["alice", "bob", "carol"] {
                group.addTask { await model.apply(.add(GitHubActor(login: login, isBot: false)), on: ref) {} }
            }
        }
        let calls = await log.calls
        let logins = calls.flatMap { $0[$0.firstIndex(of: "--add-reviewer")! + 1].split(separator: ",").map(String.init) }
        #expect(logins.sorted() == ["alice", "bob", "carol"])
        #expect(await !log.overlapped)
        #expect(model.changes.isEmpty)
    }
}

struct ReviewerRecordTests {
    @Test func olderTrialRecordsDecodeWithoutReviewers() throws {
        let json = """
            {"id": "t", "repoPath": "/r", "worktreePath": "/r", "branch": "b", "baseRef": "origin/main", "title": "T",
             "body": "", "createdAt": "2026-12-01T10:00:00Z"}
            """
        let trial = try StateCoding.decoder().decode(LocalTrial.self, from: Data(json.utf8))
        #expect(trial.reviewers == nil && trial.suggestedReviewers == nil)
        let encoded = String(decoding: try StateCoding.encoder().encode(trial), as: UTF8.self)
        #expect(!encoded.contains("reviewers"))
    }

    @Test func claudesSuggestionsAndPicksRoundTrip() throws {
        let json = """
            {"id": "t", "repoPath": "/r", "worktreePath": "/r", "branch": "b", "baseRef": "origin/main", "title": "T",
             "body": "", "createdAt": "2026-12-01T10:00:00Z", "reviewers": ["alice"],
             "suggestedReviewers": [{"login": "alice", "reason": "Wrote most of RealTime/"}, {"login": "org/infra"}]}
            """
        let trial = try StateCoding.decoder().decode(LocalTrial.self, from: Data(json.utf8))
        #expect(trial.reviewers == ["alice"])
        #expect(trial.suggestedReviewers == [
            SuggestedReviewer(login: "alice", reason: "Wrote most of RealTime/"), SuggestedReviewer(login: "org/infra"),
        ])
        let candidates = (trial.suggestedReviewers ?? []).map(ReviewerCandidate.init(claude:))
        #expect(candidates.map(\.source) == [.claude, .claude])
        #expect(candidates[1].isTeam)
        let again = try StateCoding.decoder().decode(LocalTrial.self, from: StateCoding.encoder().encode(trial))
        #expect(again == trial)
    }

    @Test func pullRequestStateKeepsDraftPicks() throws {
        let db = try TestDatabase.make()
        var state = PullRequestState(title: "T")
        try state.save(repo: "o/r", number: 1, in: db)
        #expect(PullRequestState.load(repo: "o/r", number: 1, in: db).reviewers == nil)
        state.reviewers = ["bob"]
        try state.save(repo: "o/r", number: 1, in: db)
        #expect(PullRequestState.load(repo: "o/r", number: 1, in: db).reviewers == ["bob"])
    }
}

struct ReviewerCommandTests {
    @Test func editAddsAndRemovesWithTheRepo() {
        #expect(ReviewerCommands.add(["alice", "org/team"], number: 12, repo: "o/r")
            == ["gh", "pr", "edit", "12", "--add-reviewer", "alice,org/team", "-R", "o/r"])
        #expect(ReviewerCommands.remove(["alice"], number: 12, repo: nil) == ["gh", "pr", "edit", "12", "--remove-reviewer", "alice"])
    }

    @Test func createOnlyGetsReviewersWhenSomeoneWasPicked() {
        #expect(ReviewerCommands.createFlags([]) == [])
        #expect(ReviewerCommands.createFlags(["alice", "bob"]) == ["--reviewer", "alice,bob"])
    }

    @Test func reRequestUsesAUnionRequest() {
        let args = ReviewerCommands.rerequest(pullRequestId: "PR_1", userId: "U_1")
        #expect(args.prefix(3) == ["gh", "api", "graphql"])
        #expect(args.contains("pr=PR_1") && args.contains("user=U_1"))
        #expect(ReviewerCommands.rerequestMutation.contains("union: true"))
        #expect(ReviewerCommands.idLookup(PullRequestRef(repo: "o/r", number: 3), login: "bob")?.contains("number=3") == true)
        #expect(ReviewerCommands.idLookup(PullRequestRef(repo: "bad", number: 3), login: "bob") == nil)
    }

    @Test func graphQLSendsStringsRawAndNumbersTyped() {
        #expect(GraphQL.arguments("q", ["owner": "123", "number": 4])
            == ["gh", "api", "graphql", "-f", "query=q", "-f", "owner=123", "-F", "number=4"])
        #expect(GitHubRepo.split("o/r")?.name == "r" && GitHubRepo.split("o") == nil)
    }

    @Test func displayQuotesWhatTheShellWouldSplit() {
        #expect(Shell.displayLine(["gh", "api", "graphql", "-f", "query=mutation($a: ID!) {\n  x\n}"])
            == "gh api graphql -f 'query=mutation($a: ID!) { x }'")
    }
}
