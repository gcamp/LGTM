import Foundation
import Testing
import LGTMSync
@testable import LGTMApp

/// Groups of reviews that ship together, on the Mac and as the phone sees and edits them.
@MainActor
struct ReviewGroupTests {
    private static let day = Date(timeIntervalSince1970: 1_800_000_000)

    private let db: Database
    private let store: AppStore
    private let projects: ProjectStore
    private let hub: ReviewHub
    private let actions: QuickActionRunner

    init() throws {
        db = try TestDatabase.make()
        store = AppStore(db: db)
        projects = ProjectStore(store: store, db: db)
        hub = ReviewHub(store: store)
        actions = QuickActionRunner(projects: projects, db: db)
    }

    private func trial(_ id: String, draft: Int? = nil, base: String = "origin/main", age: Double = 0) -> LocalTrial {
        LocalTrial(
            id: id, repoPath: "/r", worktreePath: "/r", branch: "b-\(id)", baseRef: base, title: "Trial \(id)", body: "",
            sessionId: nil, draftPRNumber: draft, draftPRRepo: draft == nil ? nil : "O/R", projectId: nil,
            createdAt: Self.day.addingTimeInterval(-age))
    }

    private func pr(_ number: Int, _ section: PRSection = .draft, age: Double = 0) -> RemotePR {
        RemotePR(
            repo: "O/R", number: number, title: "PR \(number)", url: URL(string: "https://github.com/O/R/pull/\(number)")!,
            headRef: "b\(number)", isDraft: section == .draft, section: section, updatedAt: Self.day.addingTimeInterval(-age))
    }

    private func list(trials: [LocalTrial] = [], prs: [RemotePR] = []) throws {
        for trial in trials { try TrialRecords.save(trial, in: db) }
        store.localTrials = trials
        store.remotePRs = prs
        projects.reload()
    }

    /// As the app does when the database reports a change.
    private func rereadTrials() throws {
        store.localTrials = try TrialRecords.all(in: db).sorted { $0.id < $1.id }
    }

    private func target(_ number: Int) -> ReviewTarget { .pullRequest(PullRequestRef(repo: "O/R", number: number)) }

    private func layout(
        _ statuses: [ReviewTarget: Set<SidebarStatus>], filter: SidebarFilter = SidebarFilter(), tails: Set<String> = [],
        collapsed: Set<ReviewGroup.ID> = []
    ) -> SidebarLayout {
        SidebarLayout(
            store.sidebar, statuses: statuses, needsUser: [], filter: filter, selection: [], collapsed: [], expandedTails: tails,
            collapsedGroups: collapsed, snoozedOnGroup: store.snoozedOnGroup)
    }

    private func performer() -> AppActionPerformer {
        AppActionPerformer(
            projects: projects, actions: .offline(hub, actions),
            poller: PRPoller(store: store), inbox: InboxPoller(store: store), issues: IssueConversations())
    }

    private func index() -> RemoteIndex {
        RemotePublisher(projects: projects, actions: .offline(hub, actions), issues: IssueConversations())
            .index(documents: [:])
    }

    private static func action(_ kind: RemoteAction.Kind) -> RemoteAction {
        RemoteAction(review: "", target: nil, headSha: nil, kind: kind)
    }

    // MARK: - One project, or none

    @Test func aGroupNeverSpansProjects() throws {
        try list(trials: [trial("a"), trial("b"), trial("c")], prs: [pr(1)])
        let project = try #require(projects.create(name: "P", members: [.trial("c")]))
        try rereadTrials()
        #expect(throws: ReviewGroupError.acrossProjects) { try projects.createGroup(of: [.trial("a"), .trial("c")]) }
        #expect(throws: ReviewGroupError.tooFew) { try projects.createGroup(of: [.trial("a"), .trial("a")]) }
        #expect(throws: ReviewGroupError.unlisted) { try projects.createGroup(of: [.trial("a"), .trial("gone")]) }
        let id = try projects.createGroup(name: " Launch ", of: [.trial("a"), .trial("b"), target(1)])
        #expect(store.sidebar.looseReviewGroups.map(\.name) == ["Launch"])
        #expect(throws: ReviewGroupError.acrossProjects) { try projects.add([.trial("c")], toGroup: id) }

        // One member leaving for a project leaves the group; all of it moving keeps it.
        projects.move([.trial("a")], to: project)
        try rereadTrials()
        #expect(store.sidebar.reviewGroup(id)?.members == ["b", "o/r#1"])
        projects.move([.trial("b"), .pullRequest("o/r#1")], to: project)
        try rereadTrials()
        #expect(store.sidebar.looseReviewGroups.isEmpty)
        #expect(store.sidebar.section(of: project).reviewGroups.map(\.members) == [["b", "o/r#1"]])
        try projects.add([.trial("a")], toGroup: id)
        #expect(store.sidebar.reviewGroup(id)?.members == ["b", "o/r#1", "a"])

        // Deleting the project frees it with its reviews.
        projects.delete(project)
        try rereadTrials()
        #expect(store.sidebar.looseReviewGroups.map(\.id) == [id])
    }

    /// The CLI and sessions move reviews without asking the app.
    @Test func aMoveMadeElsewhereShowsTheGroupWhereMostOfItIs() throws {
        try list(prs: [pr(1), pr(2), pr(3)])
        let id = try projects.createGroup(of: [target(1), target(2), target(3)])
        try ProjectRecords.create(name: "P", id: "p", in: db)
        try ProjectRecords.join("p", pullRequests: ["o/r#1"], in: db)
        projects.reload()
        #expect(store.sidebar.looseReviewGroups.map(\.members) == [["o/r#2", "o/r#3"]])
        #expect(store.sidebar.section(of: "p").reviewGroups.isEmpty)
        try ProjectRecords.join("p", pullRequests: ["o/r#2"], in: db)
        projects.reload()
        #expect(store.sidebar.section(of: "p").reviewGroups.map(\.members) == [["o/r#1", "o/r#2"]])
        #expect(store.sidebar.looseReviewGroups.isEmpty)
        try ProjectRecords.join("p", pullRequests: ["o/r#3"], in: db)
        projects.reload()
        #expect(store.sidebar.reviewGroup(id)?.members.count == 3)
    }

    @Test func aReviewIsInOneGroupAndAPairDissolvesWithoutIt() throws {
        try list(prs: [pr(1), pr(2), pr(3), pr(4)])
        let first = try projects.createGroup(of: [target(1), target(2), target(3)])
        let second = try projects.createGroup(of: [target(3), target(4)])
        #expect(store.sidebar.reviewGroup(first)?.members == ["o/r#1", "o/r#2"])
        try projects.removeFromGroup([target(4)])
        #expect(store.sidebar.reviewGroup(second) == nil && store.savedGroups.map(\.id) == [first])
        try projects.renameGroup(first, to: "  ")
        try projects.renameGroup(first, to: " Rollout ")
        #expect(store.savedGroups.map(\.name) == ["Rollout"])
        try projects.ungroup(first)
        #expect(store.savedGroups.isEmpty && store.sidebar.items.count == 4)
        #expect(try db.query("SELECT * FROM review_group_members").isEmpty)
        #expect(throws: ReviewGroupError.gone) { try projects.renameGroup(first, to: "x") }
    }

    // MARK: - Shipping

    @Test func progressFollowsTheGroupFromTrialsToReady() throws {
        try list(trials: [trial("a"), trial("b")], prs: [pr(3)])
        let id = try projects.createGroup(of: [.trial("a"), .trial("b"), target(3)])
        func progress() throws -> ShipProgress { store.progress(of: try #require(store.sidebar.reviewGroup(id))) }
        #expect(try progress().label == "3 to publish")

        try ReviewGroups.published("a", as: "o/r#1", in: db)
        try TrialRecords.delete("a", in: db)
        try rereadTrials()
        store.remotePRs = [pr(1, .awaitingReview), pr(3)]
        projects.reload()
        #expect(store.sidebar.reviewGroup(id)?.members == ["o/r#1", "b", "o/r#3"])
        #expect(try progress().label == "1 of 3 published" && progress().publishTitle == "Smart Publish…")

        try ReviewGroups.published("b", as: "o/r#2", in: db)
        store.localTrials = []
        store.remotePRs = [pr(1, .readyToMerge), pr(2, .ciFailing), pr(3, .readyToMerge)]
        projects.reload()
        #expect(try progress().label == "2 of 3 ready to merge" && progress().publishTitle == "Link PR Descriptions…")
        // The failing one merged or closed: the rest still ship together.
        store.remotePRs = [pr(1, .readyToMerge), pr(3, .readyToMerge)]
        #expect(try progress().isReady)
    }

    @Test func bothDevicesOfferSmartDeployForTheReadyPRs() async throws {
        var conflicted = pr(3, .readyToMerge)
        conflicted.hasConflicts = true
        try list(trials: [trial("a")], prs: [pr(1, .readyToMerge), pr(2, .ciFailing), conflicted])
        let targets = [target(1), target(2), target(3), .trial("a")]
        let id = try projects.createGroup(of: targets)
        func phone() throws -> RemoteIndex.Group {
            let sent = try JSONDecoder().decode(RemoteIndex.self, from: JSONEncoder().encode(index()))
            return try #require(sent.sections[0].groups?.first { $0.id == id })
        }
        #expect(actions.deployable(targets, in: store).map(\.number) == [1])
        #expect(try phone().deployable == [target(1).storageKey] && !phone().canDeploy)
        // One alone starts nothing.
        #expect(await actions.smartDeploy(targets, instructions: "", store: store).count == 1 && actions.runs.isEmpty)

        store.remotePRs = [pr(1, .readyToMerge), pr(2, .readyToMerge), conflicted]
        #expect(actions.deployable(targets, in: store).map(\.number) == [1, 2])
        #expect(try phone().deployable == [1, 2].map { target($0).storageKey } && phone().canDeploy)
        // An edit on the phone leaves it to the Mac to say again.
        let edited = index().applying(.remove(members: [.pullRequest(repo: "O/R", number: 1)]))
        #expect(edited.sections[0].groups?.first?.deployable == nil)
        #expect(ShipProgress.deploySummary(ready: 2, of: 4) == "Claude deploys the ready ones, 2 of these 4, in the order they need and follows each rollout.")
    }

    @Test func aDeployingPRIsNotDeployedAgain() throws {
        QuickActionRuns.save([QuickActionRun(
            jobId: "j", sessionId: nil, action: .smartDeploy, target: target(1), title: "", url: nil, directory: "/r",
            startedAt: Self.day, phase: .working, alsoTargets: [target(2)])], in: db)
        try list(prs: [pr(1, .readyToMerge), pr(2, .readyToMerge), pr(3, .readyToMerge)])
        let runner = QuickActionRunner(projects: projects, db: db)
        #expect(runner.deployable([1, 2, 3].map(target), in: store).map(\.number) == [3])
        #expect(runner.latestRun(for: target(2))?.jobId == "j")
        runner.dismiss(try #require(runner.activeRun(for: target(2))))
        #expect(runner.deployable([1, 2, 3].map(target), in: store).count == 3)
    }

    @Test func thePhoneRefusesToDeployAGroupThatChanged() async throws {
        try list(prs: [pr(1, .readyToMerge), pr(2, .readyToMerge), pr(3, .awaitingReview)])
        let id = try projects.createGroup(of: [target(1), target(2), target(3)])
        func deploy(_ numbers: [Int]) throws -> RemoteAction {
            let action = Self.action(.smartDeploy(.init(
                group: id, deploying: numbers.map { .init(target: .pullRequest(repo: "O/R", number: $0), headSha: "abc") }, instructions: "")))
            return try JSONDecoder().decode(RemoteAction.self, from: JSONEncoder().encode(action))
        }
        let performer = performer()
        for stale in [[1, 2, 3], [1], [1, 3]] {
            let result = await performer.perform(try deploy(stale))
            #expect(result.outcome == .refused && result.message.contains("changed since you looked"))
        }
        let moved = RemoteActionExecutor(log: RemoteActionLog(db: db), performer: RecordingPerformer(head: "def"))
        let refusal = await moved.refusal(for: try deploy([1, 2]))
        #expect(refusal?.hasPrefix("O/R#1: The branch moved") == true && refusal?.hasSuffix("so it wasn't deployed.") == true)
        let current = RemoteActionExecutor(log: RemoteActionLog(db: db), performer: RecordingPerformer(head: "abc"))
        #expect(await current.refusal(for: try deploy([1, 2])) == nil)
    }

    @Test func aTrialMirroringAGroupedDraftTakesItsPlace() throws {
        try list(prs: [pr(1), pr(2)])
        let id = try projects.createGroup(of: [target(1), target(2)])
        store.localTrials = [trial("a", draft: 1)]
        #expect(store.sidebar.reviewGroup(id)?.members == ["a", "o/r#2"])
        #expect(store.reviewGroup(containing: .trial("a"))?.id == id)
        try projects.removeFromGroup([.trial("a")])
        #expect(store.savedGroups.isEmpty)
    }

    @Test func thePromptNamesTheSharedGoal() {
        let prompt = SmartPublishPrompt(pullRequests: [pr(1), pr(2)], goal: "Launch")
        #expect(prompt.text().hasPrefix("Smart Publish from LGTM: these 2 PRs ship together as “Launch”."))
    }

    // MARK: - Lists

    @Test func bothListsKeepAGroupTogetherAndFoldItOnlyWhole() throws {
        try list(prs: [pr(1, .ciFailing), pr(2, .ciFailing, age: 1), pr(3, .awaitingReview, age: 2), pr(4, .awaitingReview, age: 3),
                       pr(5, .awaitingReview, age: 4)])
        let mixed = try projects.createGroup(of: [target(1), target(4)])
        let waiting = try projects.createGroup(of: [target(3), target(5)])
        let statuses: [ReviewTarget: Set<SidebarStatus>] = [
            target(1): [.ciFailing], target(2): [.ciFailing], target(3): [.awaitingReview], target(4): [.awaitingReview],
            target(5): [.awaitingReview],
        ]
        let loose = try #require(layout(statuses, tails: [SidebarLayout.looseKey]).loose)
        let rows = loose.rows(selection: [])
        #expect(rows.top.map(\.id) == [.group(mixed), .item(target(2))] && rows.waiting.map(\.id) == [.group(waiting)])
        // The count stays what the user can act on.
        #expect(loose.tail.actionable.count == 2 && loose.tail.waiting.count == 2)
        #expect(layout(statuses, tails: [SidebarLayout.looseKey]).reviewOrder(selection: []) == [1, 4, 2, 3, 5].map(target))
        #expect(layout(statuses, collapsed: [mixed]).reviewOrder(selection: []) == [target(2)])

        var section = RemoteIndex.Section(title: "Reviews", items: store.sidebar.loose.map { item in
            RemoteIndex.Item(
                key: item.target.storageKey, target: .pullRequest(repo: "O/R", number: 0), title: item.title, subtitle: "", status: nil,
                needsAttention: false, headSha: nil, url: nil, updatedAt: item.date, statuses: statuses[item.target] ?? [],
                isWaiting: SidebarTail.isFolded(statuses[item.target] ?? [], needsUser: false))
        })
        section.groups = index().sections[0].groups
        let phone = section.rows(for: SidebarFilter())
        let phoneRows = section.listRows(phone)
        #expect(phone.visible.count == 2 && phone.waiting.count == 2)
        #expect(phoneRows.top.map(\.id) == [.group(mixed), .item(target(2).storageKey)])
        #expect(phoneRows.waiting.map(\.id) == [.group(waiting)])
    }

    @Test func aSnoozedMemberFoldsOnItsOwn() throws {
        try list(prs: [pr(1, .ciFailing), pr(2, .ciFailing, age: 1), pr(3, .ciFailing, age: 2)])
        let id = try projects.createGroup(of: [target(1), target(2), target(3)])
        let statuses: [ReviewTarget: Set<SidebarStatus>] = [target(1): [.ciFailing], target(2): [.snoozed], target(3): [.ciFailing]]
        let rows = try #require(layout(statuses, tails: [SidebarLayout.looseKey]).loose).rows(selection: [])
        #expect(rows.top.map(\.id) == [.group(id)] && rows.waiting.map(\.id) == [.item(target(2))])
    }

    /// "Until its base merges" is how a stacked trial waits, and its base is usually in the group.
    @Test func aMemberSnoozedOnItsGroupStaysInItOnBothLists() throws {
        try list(trials: [trial("base", draft: 7), trial("top", age: 1), trial("dated", age: 2), trial("other", age: 3)])
        let id = try projects.createGroup(of: ["base", "top", "dated", "other"].map(ReviewTarget.trial))
        let outside = PullRequestRef(repo: "O/R", number: 99)
        store.snoozes = [
            "top": SnoozeRecord(wake: .merged([PullRequestRef(repo: "O/R", number: 7)]), note: nil, at: Self.day),
            "dated": SnoozeRecord(wake: .until(.distantFuture), note: nil, at: Self.day),
            "other": SnoozeRecord(wake: .merged([PullRequestRef(repo: "O/R", number: 7), outside]), note: nil, at: Self.day),
        ]
        #expect(store.snoozedOnGroup == [.trial("top")])
        let snoozed: [ReviewTarget: Set<SidebarStatus>] = [
            .trial("top"): [.snoozed], .trial("dated"): [.snoozed], .trial("other"): [.snoozed],
        ]
        let mac = try #require(layout(snoozed, tails: [SidebarLayout.looseKey]).loose)
        let rows = mac.rows(selection: [])
        #expect(rows.top.map(\.id) == [.group(id)] && mac.tail.top.map(\.target) == [.trial("base"), .trial("top")])
        #expect(rows.waiting.map(\.id) == [.item(.trial("dated")), .item(.trial("other"))] && mac.tail.actionable.count == 1)

        // As the phone gets it, so a field left out of the coding fails here.
        var section = try JSONDecoder().decode(RemoteIndex.self, from: JSONEncoder().encode(index())).sections[0]
        let phone = section.rows(for: SidebarFilter())
        #expect(phone.top.map(\.target) == [.trial("base"), .trial("top")] && phone.visible.count == 1)
        #expect(phone.snoozed.map(\.target) == [.trial("dated"), .trial("other")])
        // Its base waits on someone, so both do.
        section.items[0].isWaiting = true
        let waiting = section.rows(for: SidebarFilter())
        #expect(waiting.top.isEmpty && waiting.waiting.map(\.target) == [.trial("base"), .trial("top")])
        #expect(section.listRows(waiting).waiting.map(\.id) == [.group(id)])
        // Once the base ships, what is left waits like any snoozed review.
        section.items[0].isWaiting = false
        section.items[0].isSnoozed = true
        #expect(section.rows(for: SidebarFilter()).snoozed.count == 4)
    }

    @Test func aStackPublishesFromTheBottom() throws {
        try list(trials: [trial("top", base: "b-middle"), trial("alone", age: 1), trial("middle", base: "origin/b-base", age: 2), trial("base", age: 3)])
        let order = ["top", "alone", "middle", "base"].map(ReviewTarget.trial)
        #expect(ReviewActions.offline(hub, actions).basesFirst(order) == ["alone", "base", "middle", "top"].map(ReviewTarget.trial))
        // Branches based on each other still all publish.
        store.localTrials = [trial("x", base: "b-y"), trial("y", base: "b-x")]
        #expect(ReviewActions.offline(hub, actions).basesFirst([.trial("x"), .trial("y")]).count == 2)
    }

    @Test func aStackedTrialsUnpublishedBaseIsPushedOnce() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lgtm-base-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let repo = folder.appendingPathComponent("repo").path
        try await Shell.run(["git", "init", "-q", "--bare", "origin.git"], in: folder.path)
        try await Shell.run(["git", "init", "-q", "-b", "main", "repo"], in: folder.path)
        let commit = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "commit", "-q", "--allow-empty", "-m"]
        try await Shell.run(commit + ["one"], in: repo)
        try await Shell.run(["git", "remote", "add", "origin", "../origin.git"], in: repo)
        for branch in ["base", "merged"] { try await Shell.run(["git", "branch", branch], in: repo) }
        func pushed() async throws -> [String] {
            try await Shell.run(["git", "for-each-ref", "--format=%(refname:short) %(objectname)"], in: folder.path + "/origin.git")
                .split(separator: "\n").map(String.init)
        }

        try await Publishing.pushMissingBase("merged", in: repo) { true }
        try await Publishing.pushMissingBase("gone", in: repo) { false }
        #expect(try await pushed().isEmpty)
        try await Publishing.pushMissingBase("base", in: repo) { false }
        let first = try await pushed()
        #expect(first.count == 1 && first[0].hasPrefix("base "))
        // Already on GitHub: left as it is there, whatever the local branch has now.
        try await Shell.run(["git", "switch", "-q", "base"], in: repo)
        try await Shell.run(commit + ["two"], in: repo)
        try await Publishing.pushMissingBase("base", in: repo) { false }
        #expect(try await pushed() == first)
    }

    @Test func searchByNameAndFiltersKeepTheGroup() throws {
        try list(prs: [pr(1, .ciFailing), pr(2, .awaitingReview), pr(3, .ciFailing)])
        let id = try projects.createGroup(name: "Passkeys", of: [target(1), target(2)])
        #expect(Set(SidebarSearch("passk").apply(to: store.sidebar).items.map(\.target)) == [target(1), target(2)])
        let found = index().scoped(search: SidebarSearch("passk"), showsArchived: false, showsInbox: true, sort: .newest)
        #expect(Set(found.sections.flatMap(\.items).map(\.key)) == [target(1).storageKey, target(2).storageKey])
        let failing = layout(
            [target(1): [.ciFailing], target(2): [.awaitingReview], target(3): [.ciFailing]], filter: SidebarFilter(statuses: [.ciFailing]))
        let shown = try #require(failing.loose).rows(selection: []).top
        #expect(shown.count == 2 && shown.contains { $0.id == .group(id) })
        // Selecting the group shows all of it.
        #expect(store.sidebar.withGroupMembers([.group(id)]) == [.group(id), .review(target(1)), .review(target(2))])
    }

    // MARK: - Phone

    @Test func thePhoneShowsAnEditAtOnceAsTheMacThenMakesIt() async throws {
        try list(trials: [trial("a"), trial("b"), trial("c")])
        let id = UUID()
        let edits: [RemoteAction.GroupEdit] = [
            .create(id: id, name: "Launch", members: [.trial("a"), .trial("b")]), .add(id: id, members: [.trial("c")]),
            .rename(id: id, name: "Rollout"), .remove(members: [.trial("a")]), .remove(members: [.trial("b")]),
        ]
        var phone = index()
        #expect(phone.sections[0].groups == [])
        let performer = performer()
        for edit in edits {
            let sent = try JSONDecoder().decode(RemoteAction.self, from: JSONEncoder().encode(Self.action(.group(edit))))
            phone = phone.applying(edit)
            #expect(await performer.perform(sent).outcome == .done)
            #expect(phone.sections[0].groups?.map(\.group) == index().sections[0].groups?.map(\.group))
        }
        #expect(store.savedGroups.isEmpty)
        let gone = await performer.perform(Self.action(.group(.rename(id: id, name: "x"))))
        #expect(gone.outcome == .refused && gone.message == ReviewGroupError.gone.description)
        // A Mac without groups publishes none, and the phone makes none up.
        phone.sections[0].groups = nil
        #expect(phone.applying(edits[0]) == phone)
    }

    @Test func thePhoneRefusesToPublishAGroupThatChanged() async throws {
        try list(trials: [trial("a"), trial("b")], prs: [pr(1, .awaitingReview)])
        let id = try projects.createGroup(of: [.trial("a"), target(1)])
        let open = RemoteTarget.pullRequest(repo: "O/R", number: 1)
        func publish(_ members: [RemoteTarget], _ publishing: [RemoteTarget]) -> RemoteAction {
            Self.action(.smartPublish(.init(
                group: id, members: members, publishing: publishing.map { .init(target: $0, headSha: "abc") }, instructions: "")))
        }
        let performer = performer()
        for stale in [publish([.trial("a"), .trial("b")], [.trial("a"), .trial("b")]), publish([.trial("a"), open], [.trial("a"), open])] {
            let result = await performer.perform(stale)
            #expect(result.outcome == .refused && result.message.contains("changed since you looked"))
        }
        try projects.ungroup(id)
        #expect(await performer.perform(publish([.trial("a"), open], [.trial("a")])).outcome == .refused)

        // The branch check covers every trial and draft it would publish.
        let executor = RemoteActionExecutor(log: RemoteActionLog(db: db), performer: RecordingPerformer(head: "def"))
        #expect(await executor.refusal(for: publish([.trial("a"), open], [.trial("a")]))?.hasPrefix("a: The branch moved") == true)
        let current = RemoteActionExecutor(log: RemoteActionLog(db: db), performer: RecordingPerformer(head: "abc"))
        #expect(await current.refusal(for: publish([.trial("a"), open], [.trial("a")])) == nil)
    }
}
