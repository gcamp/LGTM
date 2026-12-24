import Foundation
import Testing
@testable import LGTMApp
import LGTMCore
import LGTMSync

/// The phone's Reviewers sheet: the Mac's rules over what the Mac published and the changes queued on the phone.
struct PhoneReviewersTests {
    private let alice = GitHubActor(login: "alice", isBot: false)
    private let carol = GitHubActor(login: "carol", isBot: false)

    private func reviewers(_ github: [(String, String)] = [], held: [String] = [], holds: Bool = false) -> RemoteReviewers {
        RemoteReviewers(
            github: github.map { ReviewerVerdict(reviewer: GitHubActor(login: $0.0, isBot: $0.0 == "ci"), verdict: $0.1) }, held: held,
            holds: holds, suggestions: [ReviewerCandidate(login: "bob", name: "Bob Roy", reason: "Owns it", source: .claude)],
            author: "me", viewer: "me", repo: "o/r")
    }

    private let people = RemotePeople(repo: "o/r", viewer: "me", people: [
        ReviewerCandidate(login: "me", name: "Robert Me", source: .search),
        ReviewerCandidate(login: "bob", avatarURL: "b.png", source: .search),
        ReviewerCandidate(login: "dana", name: "Dana Robson", source: .search),
        ReviewerCandidate(login: "o/robots", name: "Robots", isTeam: true, source: .search),
    ])

    @Test func queuedChangesShowAsTheMacShowsThemInFlight() {
        let github = [("alice", "REQUESTED"), ("bob", "APPROVED")]
        let changes: [ReviewerChange] = [.add(carol), .remove("alice"), .rerequest("bob")]
        let published = reviewers(github)
        #expect(published.entries(changes: changes) == ReviewerRoster.entries(github: published.github, held: [], changes: changes))
    }

    @Test func aTrialOrDraftHoldsPicksInsteadOfRequestingThem() {
        let draft = reviewers([("alice", "REQUESTED")], held: ["bob"], holds: true)
        let entries = draft.entries(changes: [.add(carol), .remove("bob"), .remove("alice")])
        #expect(entries.map(\.actor.login) == ["carol"] && entries.map(\.status) == [.held] && entries[0].canRemove)
        #expect(draft.entries(changes: [.add(carol), .remove("carol")]).map(\.actor.login) == ["alice", "bob"])
    }

    @Test func searchFindsTheReposPeopleOnceAndNeverTheAuthorOrSomeoneListed() {
        let published = reviewers()
        #expect(published.candidates(query: " ", people: people, changes: []).map(\.login) == ["bob"])
        let found = published.candidates(query: "rob", people: people, changes: [])
        #expect(found.map(\.login) == ["dana", "o/robots"])
        let bob = published.candidates(query: "BOB", people: people, changes: [])
        #expect(bob.map(\.source) == [.claude] && bob[0].avatarURL == "b.png")
        #expect(published.candidates(query: "", people: people, changes: [.add(GitHubActor(login: "Bob", isBot: false))]).isEmpty)
    }

    @Test func onlyAPullRequestOutForReviewWithNobodyAskedNeedsAReviewer() {
        #expect(reviewers([("ci", "COMMENTED")]).needsReviewer(changes: []))
        #expect(!reviewers([("ci", "COMMENTED")]).needsReviewer(changes: [.add(alice)]))
        #expect(!reviewers([("alice", "REQUESTED")]).needsReviewer(changes: []))
        #expect(reviewers([("alice", "REQUESTED")]).needsReviewer(changes: [.remove("alice")]))
        #expect(!reviewers(holds: true).needsReviewer(changes: []))
    }

    @Test func reviewersAndTheirChangesReachTheOtherSide() throws {
        let review = RemoteReview(key: "k", headSha: nil, diff: nil, header: nil, timeline: nil, reviewers: reviewers(held: ["bob"], holds: true))
        #expect(try SyncCoding.decoder.decode(RemoteReview.self, from: SyncCoding.encoder.encode(review)) == review)
        let older = Data(#"{"key":"k","diffOmitted":false}"#.utf8)
        #expect(try SyncCoding.decoder.decode(RemoteReview.self, from: older).reviewers == nil)
        for change in [ReviewerChange.add(alice), .remove("alice"), .rerequest("alice")] {
            let kind = RemoteAction.Kind.reviewer(change)
            #expect(try SyncCoding.decoder.decode(RemoteAction.Kind.self, from: SyncCoding.encoder.encode(kind)) == kind)
        }
        #expect(DocumentID.people("Org/Repo.js") == "people.org-repo.js")
    }

    @MainActor @Test func theMacPublishesReviewersOnlyWhereTheUserCanAsk() {
        let ref = PullRequestRef(repo: "o/r", number: 7)
        let info = PullRequestInfo(
            repo: "o/r", number: 7, url: URL(string: "https://github.com/o/r/pull/7")!, headRefName: "b", headRefOid: "x",
            baseRefName: "main", isDraft: false)
        let context = ReviewContext(
            target: .pullRequest(ref), title: "", body: "", branch: "b", baseRef: "origin/main", repoPath: nil,
            workingDirectory: nil, sessionId: nil, reviewedHead: nil, pullRequest: info, trial: nil)
        var conversation = PRConversation(url: "", updatedAt: .now, viewer: "me", state: "OPEN", isDraft: false, mergeable: "MERGEABLE")
        conversation.author = GitHubActor(login: "me", isBot: false)
        conversation.can.update = true
        let model = ReviewersModel()
        model.prepare(context)
        #expect(model.published(context, conversation: nil) == nil)
        #expect(model.published(context, conversation: conversation) == nil)
        conversation.can.requestReviewers = true
        let published = model.published(context, conversation: conversation)
        #expect(published?.repo == "o/r" && published?.holds == false && published?.needsReviewer(changes: []) == true)
        conversation.isDraft = true
        #expect(model.published(context, conversation: conversation)?.holds == true)
        conversation.state = "MERGED"
        #expect(model.published(context, conversation: conversation) == nil)
    }

    @MainActor @Test func theMacHoldsAPhonesPickOnATrial() async throws {
        let db = try TestDatabase.make()
        let store = AppStore(db: db)
        let projects = ProjectStore(store: store, db: db)
        let performer = AppActionPerformer(
            store: store, projects: projects, hub: ReviewHub(store: store), poller: PRPoller(store: store), inbox: InboxPoller(store: store),
            quickActions: QuickActionRunner(projects: projects), issues: IssueConversations())
        let id = "phone-reviewers-\(UUID().uuidString)"
        func perform(_ change: ReviewerChange) async -> RemoteActionResult {
            await performer.perform(RemoteAction(review: id, target: .trial(id), headSha: nil, kind: .reviewer(change)))
        }
        #expect(await perform(.add(alice)).outcome == .refused)
        try TrialStore.save(LocalTrial(
            id: id, repoPath: "/r", worktreePath: "/r", branch: "b", baseRef: "origin/main", title: "T", body: "", sessionId: nil,
            createdAt: TestDatabase.date))
        defer { try? TrialStore.delete(id) }
        #expect(await perform(.add(alice)).outcome == .done)
        #expect(await perform(.add(carol)).outcome == .done)
        #expect(TrialStore.record(id)?.reviewers == ["alice", "carol"])
        // Changed on the Mac since: the phone's next change starts from the record.
        var trial = try #require(TrialStore.record(id))
        trial.reviewers = ["alice", "carol", "dana"]
        try TrialStore.save(trial)
        #expect(await perform(.remove("alice")).outcome == .done)
        #expect(TrialStore.record(id)?.reviewers == ["carol", "dana"])
        #expect(await perform(.rerequest("carol")).outcome == .refused)
    }
}
