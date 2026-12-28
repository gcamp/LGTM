import Foundation
import JavaScriptCore
import LGTMSync
import Testing
@testable import LGTMApp

/// Stacks that hold trials: found from their bases, shown on both devices, and joined on GitHub when one publishes.
@MainActor
struct TrialStackTests {
    private static let day = Date(timeIntervalSince1970: 1_800_000_000)
    private static let origins = ["/r": ReviewStacks.Origin(repo: "O/R", defaultBranch: "main")]

    private func trial(_ id: String, on base: String = "origin/main", age: Double = 0, priority: TrialPriority? = nil, draft: Int? = nil) -> LocalTrial {
        LocalTrial(
            id: id, repoPath: "/r", worktreePath: "/r", branch: "me/\(id)", baseRef: base, title: "Trial \(id)", body: "",
            draftPRNumber: draft, draftPRRepo: draft.map { _ in "O/R" }, createdAt: Self.day.addingTimeInterval(-age), priority: priority)
    }

    private func pr(_ number: Int, head: String, on base: String = "main", age: Double = 0, stack: StackSlot? = nil) -> RemotePR {
        RemotePR(
            repo: "o/r", number: number, title: "PR \(number)", url: URL(string: "https://github.com/O/R/pull/\(number)")!,
            headRef: head, isDraft: false, section: .awaitingReview, updatedAt: Self.day.addingTimeInterval(-age), baseRef: base, stack: stack)
    }

    private func labels(_ stacks: ReviewStacks, _ items: [ProjectItem]) -> [String?] { items.map { stacks.slot(of: $0)?.label } }

    // MARK: - Finding them

    @Test func trialsStackOnTheBranchTheyMergeInto() {
        let trials = [trial("top", on: "origin/me/middle"), trial("alone"), trial("middle", on: "me/bottom"), trial("bottom")]
        let stacks = ReviewStacks(trials: trials, pullRequests: [], origins: Self.origins)
        #expect(labels(stacks, trials.map(ProjectItem.trial)) == ["3/3", nil, "2/3", "1/3"])
        #expect(stacks.chain(of: .trial("middle")).map(\.title) == ["Trial bottom", "Trial middle", "Trial top"])
        #expect(stacks.chain(of: .trial("alone")).isEmpty)
        // The same branch name in another repo is another branch.
        var elsewhere = trial("elsewhere", on: "me/bottom")
        elsewhere.repoPath = "/other"
        #expect(ReviewStacks(trials: [elsewhere, trials[3]], pullRequests: [], origins: Self.origins).slot(of: .trial(elsewhere)) == nil)
    }

    @Test func aTrialOnAPublishedPRCountsTheMergedOnesBelow() {
        let below = pr(7, head: "me/bottom", stack: StackSlot(number: 9, position: 2, size: 2))
        let top = trial("top", on: "me/bottom")
        let stacks = ReviewStacks(trials: [top], pullRequests: [below], origins: Self.origins)
        #expect(labels(stacks, [.pullRequest(below), .trial(top)]) == ["2/3", "3/3"])
        // Without trials a stack is GitHub's, and PRs GitHub hasn't stacked show nothing.
        let upper = pr(8, head: "me/top", on: "me/bottom")
        #expect(labels(ReviewStacks(trials: [], pullRequests: [below, upper], origins: [:]), [.pullRequest(below), .pullRequest(upper)]) == ["2/2", nil])
    }

    @Test func nothingStacksOnTheDefaultBranchOrAMirroredDraft() {
        let release = pr(1, head: "main", on: "production")
        #expect(ReviewStacks(trials: [trial("a")], pullRequests: [release], origins: Self.origins).chain(of: .trial("a")).isEmpty)
        // The trial stands for its draft.
        let stacks = ReviewStacks(
            trials: [trial("top", on: "me/bottom"), trial("bottom", draft: 5)], pullRequests: [pr(5, head: "me/bottom")], origins: Self.origins)
        #expect(stacks.chain(of: .trial("top")).map(\.target) == [.trial("bottom"), .trial("top")])
    }

    @Test func aForkGoesOnWithTheOldestAndLoopsEnd() {
        let trials = [trial("late", on: "me/base"), trial("early", on: "me/base", age: 5), trial("base", age: 9)]
        let stacks = ReviewStacks(trials: trials, pullRequests: [], origins: Self.origins)
        #expect(stacks.chain(of: .trial("base")).map(\.target) == [.trial("base"), .trial("early")])
        #expect(stacks.chain(of: .trial("late")).map(\.target) == [.trial("base"), .trial("late")])
        #expect(Set(trials.map { stacks.key(of: .trial($0)) }).count == 1)
        let loop = [trial("x", on: "me/y"), trial("y", on: "me/x")]
        #expect(ReviewStacks(trials: loop, pullRequests: [], origins: Self.origins).keepingTogether(loop.map(ProjectItem.trial)).count == 2)
    }

    // MARK: - Both lists

    @Test(arguments: [SidebarSort.newest, .priority])
    func bothListsKeepAStackTogetherWhereItsFirstOneIs(sort: SidebarSort) throws {
        let store = AppStore(db: try TestDatabase.make())
        let projects = ProjectStore(store: store, db: try TestDatabase.make())
        store.sidebarSort = sort
        defer { UserDefaults.standard.removeObject(forKey: Preferences.sidebarSortKey) }
        store.localTrials = [
            trial("top", on: "me/middle", age: 1, priority: .low), trial("urgent", age: 2, priority: .high),
            trial("middle", on: "pub", age: 3, priority: .high), trial("other", age: 4, priority: .medium),
        ]
        store.remotePRs = [pr(7, head: "pub", age: 9)]
        // The store reads origins from checkouts, and "/r" is none: a repo-like path matches the PR instead.
        store.localTrials = store.localTrials.map { var trial = $0; trial.repoPath = "o/r"; return trial }
        let stack: [ReviewTarget] = [.trial("top"), .trial("middle"), .pullRequest(PullRequestRef(repo: "o/r", number: 7))]
        let expected = sort == .newest ? stack + [.trial("urgent"), .trial("other")] : [.trial("urgent")] + stack + [.trial("other")]
        #expect(store.sidebar.items.map(\.target) == expected)

        let publisher = RemotePublisher(
            store: store, projects: projects, hub: ReviewHub(store: store), quickActions: QuickActionRunner(projects: projects, db: try TestDatabase.make()),
            issues: IssueConversations())
        let index = try JSONDecoder().decode(RemoteIndex.self, from: JSONEncoder().encode(publisher.index(documents: [:])))
        let phone = index.applying(SidebarFilter(), sort: sort).sections.flatMap(\.items)
        #expect(phone.map(\.key) == expected.map(\.storageKey))
        #expect(phone.first { $0.title == "Trial middle" }?.stack == StackSlot(position: 2, size: 3))
        #expect(phone.filter(index.isStackedWithPullRequest).map(\.title) == ["Trial top", "Trial middle"])
    }

    // MARK: - The header

    @Test func theHeaderListsTrialsOverGitHubsStack() throws {
        let below = pr(7, head: "me/bottom", stack: StackSlot(number: 9, position: 2, size: 2))
        let stacks = ReviewStacks(trials: [trial("top", on: "me/bottom")], pullRequests: [below], origins: Self.origins)
        func entry(_ number: Int, _ state: String) -> PullRequestStack.Entry {
            .init(number: number, title: "On GitHub \(number)", state: state, isDraft: false, url: "https://github.com/O/R/pull/\(number)", headRef: "h\(number)")
        }
        let gitHub = PullRequestStack(number: 9, base: "main", entries: [entry(6, "MERGED"), entry(7, "OPEN")])
        let document = try #require(StackDocument(of: .trial("top"), in: stacks, gitHub: gitHub))
        #expect(document.title == "Stack #9" && document.label == "3/3" && document.base == "main")
        #expect(document.entries.map(\.state) == ["merged", "open", "trial"] && document.entries.map(\.isCurrent) == [false, false, true])
        #expect(StackDocument(of: .trial("gone"), in: stacks, gitHub: nil) == nil)

        let page = try page()
        page.evaluateScript("state.header = { stack: \(String(decoding: try JSONEncoder().encode(document), as: UTF8.self)) }; discussion.menu = 'stack';")
        let html = try #require(page.evaluateScript("stackPillHTML()")?.toString())
        let order = ["Trial top", "PR 7", "On GitHub 6"].compactMap { html.range(of: $0)?.lowerBound }
        #expect(html.contains("3/3") && order.count == 3 && order == order.sorted())
        #expect(html.contains(#"data-action="open-review" data-key="o_r_7""#))
        #expect(html.contains(#"data-action="open-pr" data-url="https://github.com/O/R/pull/6""#))
        #expect(html.contains(#"class="current" data-action="open-review" data-key="trial_top""#))
    }

    private func page() throws -> JSContext {
        let context = try #require(JSContext())
        context.evaluateScript("var document = { addEventListener() {}, getElementById() { return null; } };" +
            "var window = { addEventListener() {}, webkit: { messageHandlers: {} } }; var ResizeObserver = function () {};")
        let page = try #require(WebResources.text("diff.html"))
        for name in page.matches(of: /<script src="(?<name>[\w.-]+)"><\/script>/).map({ String($0.name) }) {
            context.evaluateScript(WebResources.text(name))
        }
        return context
    }

    // MARK: - Publishing

    private func layer(_ number: Int, stack: Int? = nil, entries: [Int] = []) -> StackLinking.Layer {
        let nodes = entries.enumerated().map { StackLinking.Stack.Entry(position: $0.offset + 1, pullRequest: .init(number: $0.element)) }
        return StackLinking.Layer(
            number: number, headRefName: "b\(number)", baseRefName: "b\(number - 1)", viewerDidAuthor: true, isCrossRepository: false,
            stack: stack.map { .init(number: $0, entries: .init(nodes: nodes)) })
    }

    private func plan(_ layer: StackLinking.Layer, below: [StackLinking.Layer] = [], above: [StackLinking.Layer] = []) -> StackLinking.Plan {
        StackLinking.Plan(layer, below: below, above: above)
    }

    @Test func publishingStartsOrGrowsTheStack() {
        #expect(plan(layer(1)) == .none)
        #expect(plan(layer(2), below: [layer(1)]) == .create([1, 2]))
        // The base published after what is built on it.
        #expect(plan(layer(1), above: [layer(2), layer(3)]) == .create([1, 2, 3]))
        let stacked = layer(2, stack: 9, entries: [1, 2])
        #expect(plan(layer(3), below: [stacked]) == .add([3], to: 9))
        #expect(plan(layer(4), below: [stacked, layer(3)], above: [layer(5)]) == .add([3, 4, 5], to: 9))
        // A draft that was in its stack already.
        #expect(plan(layer(3, stack: 9, entries: [1, 2, 3]), below: [stacked]) == .none)
    }

    @Test func whatGitHubCantStackIsSaid() {
        for blocked in [
            plan(layer(4), below: [layer(2, stack: 9, entries: [1, 2, 3])]), plan(layer(1), above: [layer(2, stack: 9, entries: [2, 3])]),
        ] {
            guard case .blocked(let reason) = blocked else { Issue.record("\(blocked) isn't blocked"); continue }
            #expect(reason.contains("#9") && blocked.arguments(repo: "O/R") == nil)
        }
        let refused = Shell.Failure(command: "gh", status: 1, stderr: "gh: Invalid (HTTP 422)", stdout: #"{"message":"PRs must form a chain"}"#)
        #expect(StackLinking.refusal(refused) == "PRs must form a chain")
    }

    @Test func linkingUsesGitHubsStacksEndpoints() {
        #expect(StackLinking.Plan.create([1, 2]).arguments(repo: "O/R")
            == ["gh", "api", "--method", "POST", "repos/O/R/stacks", "-F", "pull_requests[]=1", "-F", "pull_requests[]=2"])
        #expect(StackLinking.Plan.add([3], to: 9).arguments(repo: "O/R")
            == ["gh", "api", "--method", "POST", "repos/O/R/stacks/9/add", "-F", "pull_requests[]=3"])
    }
}
