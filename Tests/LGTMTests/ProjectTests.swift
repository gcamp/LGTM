import Foundation
import Testing
@testable import LGTMApp

struct ProjectTests {
    private let day = Date(timeIntervalSince1970: 1_800_000_000)

    private func trial(_ id: String, session: String? = nil, project: ProjectID? = nil, draft: Int? = nil, age: Double = 0) -> LocalTrial {
        LocalTrial(
            id: id, repoPath: "/r", worktreePath: "/r", branch: "b-\(id)", baseRef: "origin/main", title: "Trial \(id)", body: "",
            sessionId: session, draftPRNumber: draft, draftPRRepo: draft == nil ? nil : "O/R", projectId: project,
            createdAt: day.addingTimeInterval(-age))
    }

    private func pr(_ number: Int, branch: String? = nil, title: String? = nil, age: Double = 0) -> RemotePR {
        RemotePR(
            repo: "O/R", number: number, title: title ?? "PR \(number)", url: URL(string: "https://github.com/O/R/pull/\(number)")!,
            headRef: branch ?? "b\(number)", isDraft: true, section: .draft, updatedAt: day.addingTimeInterval(-age))
    }

    private func project(_ id: String, sessions: [String] = [], trials: [String] = [], prs: [String] = [], detached: [String] = []) -> Project {
        Project(id: id, name: id, createdAt: day.addingTimeInterval(-86400), sessionIds: sessions, trialIds: trials, pullRequests: prs, detached: detached)
    }

    @MainActor @Test func phoneSuggestionsUseCurrentMembershipAndTheMacProjectStore() async throws {
        let db = try TestDatabase.make()
        let store = AppStore(db: db)
        let projects = ProjectStore(store: store, db: db)
        let hub = ReviewHub(store: store)
        let actions = QuickActionRunner(projects: projects)
        let issues = IssueConversations()
        let publisher = RemotePublisher(store: store, projects: projects, hub: hub, quickActions: actions, issues: issues)
        let performer = AppActionPerformer(store: store, projects: projects, hub: hub, poller: PRPoller(store: store),
                                           inbox: InboxPoller(store: store), quickActions: actions, issues: issues)
        store.localTrials = [trial("a", session: "s"), trial("b", session: "s")]
        let index = publisher.index(documents: [:])
        let suggestion = try #require(index.suggestions?.first)
        let search = index.scoped(search: SidebarSearch("trial B-A"), showsArchived: false, showsInbox: true, sort: .newest)
        #expect(search.suggestions == nil && search.sections.first?.items.map(\.title) == ["Trial a"])
        let create = RemoteAction(review: "", target: nil, headSha: nil,
                                  kind: .createProject(suggestion: suggestion.id, members: suggestion.members, name: "Phone Project"))
        store.localTrials.append(trial("c", session: "s"))
        let stale = await performer.perform(create)
        #expect(stale.outcome == .refused && store.projects.isEmpty)
        store.localTrials.removeLast()
        let created = await performer.perform(create)
        #expect(created.outcome == .done && store.projects.first?.name == "Phone Project")
        store.localTrials += [trial("d", session: "other"), trial("e", session: "other")]
        let dismissed = await performer.perform(RemoteAction(review: "", target: nil, headSha: nil,
                                                              kind: .dismissSuggestion(id: "other")))
        #expect(dismissed.outcome == .done && projects.suggestions.isEmpty)
    }

    @MainActor @Test func shippingGroupsStayWithinOneProjectAndFollowPublication() throws {
        let db = try TestDatabase.make()
        let store = AppStore(db: db)
        let projects = ProjectStore(store: store, db: db)
        let p = try ProjectRecords.create(name: "Feature", in: db)
        store.localTrials = [trial("a"), trial("b"), trial("c", project: p.id)]
        for trial in store.localTrials { try TrialRecords.save(trial, in: db) }
        store.remotePRs = [pr(1), pr(2)]
        projects.reload()
        let loose = ReviewGroup(name: "Rollout", members: ["a", "b"])
        #expect(!projects.changeGroup(nil, to: ReviewGroup(name: "Mixed", members: ["a", "c"])))
        #expect(projects.changeGroup(nil, to: loose))
        #expect(ReviewGroup.ordered(["a", "c", "b"], groups: [loose], key: { $0 }) == ["a", "b", "c"])
        #expect(!projects.changeGroup(nil, to: ReviewGroup(name: "Overlap", members: ["a", "o/r#1"])))
        #expect(SidebarSearch("Rollout").apply(to: store.sidebar, reviewGroups: projects.reviewGroups).items.count == 2)
        projects.move([.trial("a"), .trial("b")], to: p.id)
        var moved = loose
        moved.projectID = p.id
        #expect(projects.reviewGroups == [moved])
        #expect(!projects.changeGroup(loose, to: nil))
        var expanded = moved
        expanded.members.append("c")
        #expect(projects.changeGroup(moved, to: expanded))
        projects.move([.trial("c")], to: nil)
        #expect(projects.reviewGroups == [moved])
        try ReviewGroups.published("a", as: "o/r#1", in: db)
        try TrialRecords.delete("a", in: db)
        moved.members[0] = "o/r#1"
        #expect(try ReviewGroups.all(in: db) == [moved])
        try ProjectRecords.delete(p.id, in: db)
        moved.projectID = nil
        #expect(try ReviewGroups.all(in: db) == [moved])
        #expect(try ReviewGroups.replace(moved, with: nil, in: db))
        #expect(try ReviewGroups.all(in: db).isEmpty)
        #expect(try TrialRecords.record("b", in: db) != nil)
    }

    @MainActor @Test func phoneGroupsRejectMixedScopesAndStalePublishes() async throws {
        let db = try TestDatabase.make()
        let store = AppStore(db: db)
        let projects = ProjectStore(store: store, db: db)
        let hub = ReviewHub(store: store)
        let actions = QuickActionRunner(projects: projects)
        let issues = IssueConversations()
        let publisher = RemotePublisher(store: store, projects: projects, hub: hub, quickActions: actions, issues: issues)
        let performer = AppActionPerformer(store: store, projects: projects, hub: hub, poller: PRPoller(store: store),
                                           inbox: InboxPoller(store: store), quickActions: actions, issues: issues)
        let p = try ProjectRecords.create(name: "One", in: db)
        projects.reload()
        store.localTrials = [trial("a"), trial("b"), trial("c", project: p.id)]
        let group = ReviewGroup(name: "Rollout", members: ["a", "b"])
        func action(_ kind: RemoteAction.Kind) -> RemoteAction {
            RemoteAction(review: "", target: nil, headSha: nil, kind: kind)
        }
        let create = action(.changeGroup(original: nil, updated: group))
        let result = await performer.perform(create)
        #expect(result.outcome == .done)
        let index = publisher.index(documents: [:])
        #expect(index.reviewGroups == [group])
        let matches = index.scoped(search: SidebarSearch("Rollout"), showsArchived: false, showsInbox: true, sort: .newest)
        #expect(matches.sections.flatMap(\.items).count == 2)
        var changed = group
        changed.members.append("c")
        let mixed = await performer.perform(action(.changeGroup(original: group, updated: changed)))
        #expect(mixed.outcome == .refused)
        let publish = action(.publishGroup(group, heads: [:], instructions: ""))
        let missing = await performer.perform(publish)
        #expect(missing.outcome == .refused)
        #expect(projects.changeGroup(group, to: nil))
        let stale = await performer.perform(publish)
        #expect(stale.outcome == .refused)
    }

    @Test func trialMembershipPrefersItsOwnProjectThenListThenSession() {
        let projects = [project("a", sessions: ["s1"]), project("b", trials: ["t2"]), project("c")]
        #expect(ProjectMembership.project(for: trial("t1", session: "s1", project: "c"), in: projects)?.id == "c")
        #expect(ProjectMembership.project(for: trial("t2", session: "s1"), in: projects)?.id == "b")
        #expect(ProjectMembership.project(for: trial("t3", session: "s1"), in: projects)?.id == "a")
        #expect(ProjectMembership.project(for: trial("t4", session: "s9"), in: projects) == nil)
        #expect(ProjectMembership.project(for: trial("t5", session: "s1", project: "gone"), in: projects)?.id == "a")
    }

    @Test func pullRequestJoinsTheProjectOfTheSessionThatMadeIt() {
        let projects = [project("a", sessions: ["s1"], detached: ["o/r#3"]), project("b", prs: ["o/r#2"])]
        var index = SessionIndex()
        index.creatorByPullRequest = ["o/r#1": "s1", "o/r#2": "s1", "o/r#3": "s1"]
        index.sessionByBranch = ["b4": "s1", "main": "s1"]
        #expect(ProjectMembership.project(forPullRequest: "o/r#1", creator: index.creator(of: pr(1)), in: projects)?.id == "a")
        #expect(ProjectMembership.project(forPullRequest: "o/r#2", creator: index.creator(of: pr(2)), in: projects)?.id == "b")
        #expect(ProjectMembership.project(forPullRequest: "o/r#3", creator: index.creator(of: pr(3)), in: projects) == nil)
        #expect(index.creator(of: pr(4)) == "s1")
        #expect(index.creator(of: pr(5, branch: "main")) == nil)
    }

    @Test func groupsByProjectNewestFirstAndKeepsTheRestLoose() {
        let projects = [project("old", trials: ["t1"]), project("new", prs: ["o/r#2"]), Project(id: "arch", name: "arch", createdAt: day, trialIds: ["t3"], archived: true)]
        let trials = [trial("t1", age: 500), trial("t3"), trial("t4", draft: 9)]
        let prs = [pr(2, age: 10), pr(9), pr(5, age: 100), pr(6, age: 50)]
        let grouping = ProjectMembership.grouping(projects: projects, trials: trials, pullRequests: prs, index: SessionIndex(), includeArchived: false)
        #expect(grouping.groups.map(\.id) == ["new", "old"])
        #expect(grouping.groups[0].items.map(\.target) == [.pullRequest(PullRequestRef(repo: "O/R", number: 2))])
        // t3 sits in an archived project, so it stays hidden; #9 is mirrored by t4.
        #expect(grouping.loose.map(\.target) == [.trial("t4"), .pullRequest(PullRequestRef(repo: "O/R", number: 6)), .pullRequest(PullRequestRef(repo: "O/R", number: 5))])
        let all = ProjectMembership.grouping(projects: projects, trials: trials, pullRequests: prs, index: SessionIndex(), includeArchived: true)
        #expect(all.groups.map(\.id) == ["arch", "new", "old"])
    }

    @Test func sortsItemsAndProjectsByPriorityThenNewest() {
        var trials = [trial("low", age: 1), trial("plain"), trial("oldHigh", age: 9), trial("high", age: 5), trial("critical", age: 500)]
        for (index, priority) in [TrialPriority.low, nil, .high, .high, .critical].enumerated() { trials[index].priority = priority }
        let projects = [project("recent", trials: ["low"]), project("urgent", trials: ["critical"])]
        let grouping = ProjectMembership.grouping(
            projects: projects, trials: trials, pullRequests: [pr(1, age: -10)], index: SessionIndex(), includeArchived: false, sort: .priority)
        #expect(grouping.groups.map(\.id) == ["urgent", "recent"])
        #expect(grouping.loose.map(\.title) == ["Trial high", "Trial oldHigh", "PR 1", "Trial plain"])
    }

    @Test func suggestsOnlySessionsThatMadeSeveralLooseItems() {
        var index = SessionIndex()
        index.creatorByPullRequest = ["o/r#1": "s1", "o/r#2": "s1", "o/r#3": "s2", "o/r#4": "s3", "o/r#5": "s3"]
        index.titles = ["s1": "widgetLib bug hunt"]
        let loose: [ProjectItem] = [.pullRequest(pr(1)), .pullRequest(pr(2)), .pullRequest(pr(3)), .pullRequest(pr(4)), .pullRequest(pr(5)),
                                    .trial(trial("t1", session: "s2"))]
        let suggestions = ProjectMembership.suggestions(loose: loose, index: index, dismissed: ["s3"])
        #expect(suggestions.map(\.sessionId) == ["s1", "s2"])
        #expect(suggestions[0].name == "widgetLib bug hunt")
        #expect(Set(suggestions[1].members) == [.pullRequest("o/r#3"), .trial("t1")])
    }

    @Test func namesSuggestionsShortly() {
        let plan = ["namedstruct 3.1 item 2: remove v2", "namedstruct 3.1 item 5: declare features"]
        #expect(ProjectMembership.suggestedName(titles: plan, sessionTitle: "something else", firstPrompt: nil) == "namedstruct 3.1")
        #expect(ProjectMembership.suggestedName(titles: ["a: x", "b: y"], sessionTitle: "USD subcomponent bug hunt", firstPrompt: nil) == "USD subcomponent bug hunt")
        let cluster = ["Read the data bucket from GCS instead of through Cloudflare", "Read bgtfs and feeds in-cluster instead of through the public hosts",
                       "USDD: point USD runners at in-cluster detours and RT-data APIs"]
        let longTitle = "Add a public download node pool and tinyproxy downtime alerts to staging"
        #expect(ProjectMembership.suggestedName(titles: cluster, sessionTitle: longTitle, firstPrompt: "p") == "Add a public download node…")
        #expect(ProjectMembership.suggestedName(titles: cluster, sessionTitle: nil, firstPrompt: nil) == "In-cluster")
        #expect(ProjectMembership.suggestedName(titles: ["One", "Two"], sessionTitle: nil, firstPrompt: "let's start work on the big refactor now") == "let's start work on the…")
    }

    @Test func namesReviewsByTheirRepo() {
        let titles = ["Require a token to upload", "Limit uploads per user", "Require a signature on webhooks", "Escape names"]
        let repos = ["PageEditor", "PageEditor", "pageeditor", "infra"]
        #expect(ProjectMembership.suggestedName(titles: titles, repos: repos, sessionTitle: "Instance code security review", firstPrompt: nil) == "PageEditor security review")
        #expect(ProjectMembership.suggestedName(titles: titles, repos: ["a", "a", "b", "c"], sessionTitle: "Code security review", firstPrompt: nil) == "Security review of 3 repos")
        #expect(ProjectMembership.suggestedName(titles: titles, repos: repos, sessionTitle: "Security review: infra", firstPrompt: nil) == "Security review: infra")
        let prompt = "[T3 Code: the agent in T3 thread \"x\" sent this message, not the user.]\n\nCan you help me audit for security issues here? One trial per fix"
        #expect(ProjectMembership.suggestedName(titles: titles, repos: repos, sessionTitle: nil, firstPrompt: prompt) == "PageEditor security audit")
        // "Require" is a verb, and only half of the titles have it.
        #expect(ProjectMembership.suggestedName(titles: titles, repos: repos, sessionTitle: nil, firstPrompt: nil) == "Require a token to upload")
    }

    @Test func movingOutDetachesFromTheSessionsProject() {
        let projects = [project("a", sessions: ["s1"]), project("b")]
        let moved = ProjectMembership.move(.pullRequest("o/r#1"), session: "s1", to: "b", in: projects)
        #expect(moved[0].detached == ["o/r#1"] && moved[1].pullRequests == ["o/r#1"])
        #expect(ProjectMembership.project(forPullRequest: "o/r#1", creator: "s1", in: moved)?.id == "b")
        let back = ProjectMembership.move(.pullRequest("o/r#1"), session: "s1", to: "a", in: moved)
        #expect(back[0].detached.isEmpty && back[0].pullRequests == ["o/r#1"] && back[1].pullRequests.isEmpty)
        let loose = ProjectMembership.move(.trial("t1"), session: "s1", to: nil, in: [project("a", sessions: ["s1"], trials: ["t1"])])
        #expect(loose[0].trialIds.isEmpty && loose[0].detached == ["t1"])
        #expect(ProjectMembership.project(for: trial("t1", session: "s1"), in: loose) == nil)
    }

    @Test func mergeFoldsEverythingIntoTheTarget() {
        let projects = [project("a", sessions: ["s1"], trials: ["t1"], prs: ["o/r#1"]), project("b", sessions: ["s2", "s1"], prs: ["o/r#2"], detached: ["t1"])]
        let merged = ProjectMembership.merge("b", into: "a", in: projects)
        #expect(merged.map(\.id) == ["a"])
        #expect(merged[0].sessionIds == ["s1", "s2"] && merged[0].pullRequests == ["o/r#1", "o/r#2"] && merged[0].detached.isEmpty)
    }

    @Test func slugsAreUniqueAndDirectorySafe() {
        #expect(Project.slug(for: "namedstruct 3.1", taken: []) == "namedstruct-3-1")
        #expect(Project.slug(for: "Bug hunt!", taken: ["bug-hunt"]) == "bug-hunt-2")
        #expect(Project.slug(for: "???", taken: []) == "project")
    }

    @Test func readsPullRequestLinksBranchesAndTitlesFromATranscript() {
        let text = """
            {"type":"user","gitBranch":"main","sessionId":"s1","message":{"content":"hi"}}
            {"type":"user","gitBranch":"gcamp/a","sessionId":"s1"}
            {"type":"pr-link","sessionId":"s1","prNumber":7,"prRepository":"O/R","timestamp":"2026-12-05T03:19:52.862Z"}
            {"type":"custom-title","customTitle":"Old","sessionId":"s1"}
            {"type":"custom-title","customTitle":"Bug hunt","sessionId":"s1"}
            """
        let facts = SessionIndexer.facts(in: Data(text.utf8), sessionId: "s1", created: day)
        #expect(facts.branches == ["main", "gcamp/a"])
        #expect(facts.links.map(\.key) == ["o/r#7"])
        #expect(facts.title == "Bug hunt")
        let later = TranscriptFacts(
            sessionId: "s2", created: day.addingTimeInterval(60),
            links: [.init(key: "o/r#7", sessionId: "s2", at: "2026-12-06T00:00:00Z")], branches: ["gcamp/a"])
        let index = SessionIndexer.merge([later, facts])
        #expect(index.creatorByPullRequest["o/r#7"] == "s1" && index.sessionByBranch["gcamp/a"] == "s1")
    }
}

struct ProjectReviewMessageTests {
    @Test func namesTheProjectAndItsNotes() {
        var context = ReviewContext(
            target: .trial("t"), title: "T", body: "", branch: "gcamp/t", baseRef: "origin/main", repoPath: nil,
            workingDirectory: nil, sessionId: nil, reviewedHead: nil, pullRequest: nil, trial: nil)
        let plain = ReviewFormatter.message(for: context, overall: "Looks good", comments: [], followUps: [], threads: [])
        #expect(!plain.contains("LGTM project"))
        context.projectId = "bug-hunt"
        context.projectName = "Bug hunt"
        let message = ReviewFormatter.message(for: context, overall: "Looks good", comments: [], followUps: [], threads: [])
        #expect(message.contains("LGTM project “Bug hunt” (`bug-hunt`)"))
        #expect(message.contains(LGTMPaths.projectNotes("bug-hunt").path))
    }

    @Test func readsThePullRequestKeyFromItsURL() {
        #expect(PullRequestRef.parse("https://github.com/Acme/namedstruct/pull/106")?.key == "acme/namedstruct#106")
        #expect(PullRequestRef.parse("https://github.com/Acme/namedstruct") == nil)
    }
}
