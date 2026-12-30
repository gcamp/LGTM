import Foundation
import Testing
import LGTMSync
@testable import LGTMApp

/// Threads started from a project, on the Mac and from the phone.
@MainActor
struct ProjectThreadTests {
    private static let day = Date(timeIntervalSince1970: 1_800_000_000)
    private static let api = Checkout(name: "Acme/API", path: "/dev/api")
    private static let web = Checkout(name: "Acme/web", path: "/dev/web")
    private static let infra = Checkout(name: "Acme/infra", path: "/dev/infra")
    private static let docs = Checkout(name: "Acme/docs", path: "/dev/docs")

    private static let unused = Checkout(name: "Acme/attic", path: "/dev/attic")

    private let db: Database
    private let store: AppStore
    private let projects: ProjectStore
    private let actions: QuickActionRunner

    init() throws {
        db = try TestDatabase.make()
        store = AppStore(db: db)
        projects = ProjectStore(store: store, db: db)
        actions = QuickActionRunner(projects: projects, db: db)
        projects.checkouts = [Self.api, Self.unused, Self.docs, Self.infra, Self.web]
    }

    private func pr(_ repo: String, _ number: Int, age: Double) -> RemotePR {
        RemotePR(
            repo: repo, number: number, title: "PR \(number)", url: URL(string: "https://github.com/\(repo)/pull/\(number)")!,
            headRef: "b\(number)", isDraft: true, section: .draft, updatedAt: Self.day.addingTimeInterval(-age))
    }

    private func trial(_ id: String, repo: String, project: ProjectID, age: Double) -> LocalTrial {
        LocalTrial(
            id: id, repoPath: repo, worktreePath: repo, branch: "b-\(id)", baseRef: "origin/main", title: "Trial \(id)", body: "",
            projectId: project, createdAt: Self.day.addingTimeInterval(-age))
    }

    /// Open work in web, then api and a repo off GitHub; infra only had a PR that merged. Docs has a review in no project.
    private func makeProject(archived: Bool = false) throws -> ProjectGroup {
        try ProjectRecords.save(
            Project(
                id: "rollout", name: "Rollout", createdAt: Self.day, pullRequests: ["acme/infra#9", "acme/api#1"], archived: archived),
            in: db)
        store.remotePRs = [pr("acme/api", 1, age: 20), pr("acme/docs", 5, age: 0)]
        store.localTrials = [
            trial("w", repo: "/dev/web", project: "rollout", age: 10), trial("x", repo: "/dev/local", project: "rollout", age: 30),
        ]
        projects.reload()
        return try #require(store.allProjects.groups.first { $0.id == "rollout" })
    }

    private func phoneIndex() throws -> RemoteIndex {
        let index = RemotePublisher(
            store: store, projects: projects, hub: ReviewHub(store: store), quickActions: actions, issues: IssueConversations()
        ).index(documents: [:])
        return try JSONDecoder().decode(RemoteIndex.self, from: JSONEncoder().encode(index))
    }

    @Test(arguments: [false, true]) func bothDevicesOfferTheSameRepos(archived: Bool) throws {
        let mac = projects.threadCheckouts(for: try makeProject(archived: archived))
        #expect(mac.own == [Self.web, Self.api, Checkout(name: "local", path: "/dev/local"), Self.infra])
        #expect(mac.others == [Self.docs])
        #expect(mac.preferred == Self.web)
        #expect(mac.checkout(at: "/dev/docs") == Self.docs && mac.checkout(at: "/etc") == nil && mac.checkout(at: nil) == nil)

        let index = try phoneIndex()
        #expect(index.threadCheckouts(for: try #require(index.sections.first { $0.projectID == "rollout" })) == mac)
    }

    @Test func aProjectWithoutReposLeavesTheChoice() throws {
        let id = try #require(projects.create(name: "Empty"))
        let checkouts = projects.threadCheckouts(for: try #require(projects.group(id)))
        #expect(checkouts.own.isEmpty && checkouts.preferred == nil && checkouts.others.count == 5)
        store.remotePRs = [pr("acme/docs", 5, age: 0)]
        #expect(projects.threadCheckouts(for: try #require(projects.group(id))).others == [Self.docs])
    }

    @Test func thePhoneOffersNoThreadOnLooseReviewsOrWithAnOlderMac() throws {
        store.remotePRs = [pr("acme/api", 1, age: 0)]
        let index = try phoneIndex()
        #expect(index.threadCheckouts(for: index.sections[0]) == nil)
        var older = RemoteIndex.Section(title: "Rollout", items: [])
        older.projectID = "rollout"
        #expect(index.threadCheckouts(for: older) == nil)
    }

    @Test func anEmptyProjectIsDoneOnceEveryReviewIsKnownAndNoThreadRuns() throws {
        let id = try #require(projects.create(name: "Empty"))
        #expect(try phoneIndex().sections[0].isDone == false)
        store.hasReadPullRequests = true
        #expect(try phoneIndex().sections[0].isDone == false)
        store.hasReadSessionIndex = true
        #expect(try phoneIndex().sections[0].isDone == true)
        QuickActionRuns.save([QuickActionRun(
            jobId: "j", sessionId: nil, action: .newThread, target: nil, title: "", url: nil, directory: "/dev/web",
            projectId: id, startedAt: Self.day, phase: .working)], in: db)
        let running = QuickActionRunner(projects: projects, db: db)
        #expect(ReviewHub(store: store).doneProjects(store.sidebar, quickActions: running).isEmpty)
    }

    @Test func theMacRefusesAThreadItCannotStart() async throws {
        _ = try makeProject()
        let performer = AppActionPerformer(
            store: store, projects: projects, hub: ReviewHub(store: store), poller: PRPoller(store: store),
            inbox: InboxPoller(store: store), quickActions: actions, issues: IssueConversations())
        func start(_ project: String, _ checkout: String, _ instructions: String) async throws -> RemoteActionResult {
            let kind = RemoteAction.Kind.startThread(.init(project: project, checkout: checkout, instructions: instructions))
            let action = RemoteAction(review: "", target: nil, headSha: nil, kind: kind)
            return await performer.perform(try JSONDecoder().decode(RemoteAction.self, from: JSONEncoder().encode(action)))
        }
        #expect(try await start("gone", "/dev/web", "Go").message == "That project is gone.")
        #expect(try await start("rollout", "/etc", "Go").message.contains("no longer has that repo"))
        #expect(try await start("rollout", "/dev/web", " \n").outcome == .refused)
        #expect(actions.runs.isEmpty)
    }

    @Test func thePromptCarriesTheProject() throws {
        let brief = ProjectBrief(id: "rollout", name: "Rollout", notesPath: "/p/NOTES.md", notes: "Ship web last.")
        let prompt = ProjectThreadPrompt(
            project: brief, checkout: Self.web, defaultBranch: "develop", items: try makeProject().items)
        let text = prompt.text(instructions: " Check the logs. \n")
        #expect(text.hasPrefix("New thread from LGTM in the project “Rollout”."))
        #expect(text.contains("- Repo: Acme/web, main checkout at /dev/web\n- Project: `rollout`"))
        #expect(text.contains("from an up-to-date `origin/develop`"))
        #expect(text.contains("## Task\n\nCheck the logs.\n\n## Open in this project"))
        #expect(text.contains("- Trial `w` “Trial w”: `b-w` in /dev/web"))
        #expect(text.contains("- PR https://github.com/acme/api/pull/1 “PR 1”: `b1`"))
        #expect(text.hasSuffix("## Project notes (/p/NOTES.md)\n\nShip web last."))
        let bare = ProjectThreadPrompt(project: brief, checkout: Self.web).text(instructions: "Go")
        #expect(!bare.contains("Open in this project") && bare.contains("the repo's default branch"))
    }

    @Test func aThreadIsNamedAfterItsFirstLine() {
        #expect(ProjectThreadPrompt.title(project: "Rollout", instructions: "\n  Check the logs \nthen fix") == "Rollout: Check the logs")
        let long = ProjectThreadPrompt.title(project: "R", instructions: String(repeating: "a", count: 80))
        #expect(long == "R: \(String(repeating: "a", count: 60))…")
    }

    @Test func aRunOnNoReviewIsKeptAndHoldsNone() throws {
        let run = QuickActionRun(
            jobId: "j", sessionId: nil, action: .newThread, target: nil, title: "Rollout: Go", url: nil, directory: "/dev/web",
            projectId: "rollout", startedAt: Self.day, phase: .working)
        QuickActionRuns.save([run], in: db)
        #expect(QuickActionRuns.load(in: db) == [run])
        #expect(!run.covers(.trial("w")))
        try db.execute("UPDATE quick_action_runs SET target = 'unreadable'")
        #expect(QuickActionRuns.load(in: db).isEmpty)
    }
}
