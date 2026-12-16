import Foundation
import JavaScriptCore
import Testing
@testable import LGTMApp

struct StackTests {
    private static let stackJSON = """
        {"number":43490,"baseRefName":"main","entries":{"nodes":[
          {"position":3,"pullRequest":{"number":43495,"title":"Top","state":"OPEN","isDraft":true,
            "url":"https://github.com/O/R/pull/43495","headRefName":"gcamp/top","headRefOid":"ccc"}},
          {"position":1,"pullRequest":{"number":43488,"title":"Bottom","state":"MERGED","isDraft":false,
            "url":"https://github.com/O/R/pull/43488","headRefName":"gcamp/bottom","headRefOid":"aaa"}},
          {"position":2,"pullRequest":{"number":43489,"title":"Middle","state":"OPEN","isDraft":false,
            "url":"https://github.com/O/R/pull/43489","headRefName":"gcamp/middle","headRefOid":"bbb"}}]}}
        """

    private func stack(_ json: String = Self.stackJSON) throws -> PullRequestStack {
        try JSONDecoder().decode(PullRequestStack.Response.self, from: Data(json.utf8)).stack
    }

    private func entry(_ number: Int, state: String = "OPEN", draft: Bool = false) -> PullRequestStack.Entry {
        .init(number: number, title: "PR \(number)", state: state, isDraft: draft, url: "https://github.com/O/R/pull/\(number)",
              headRef: "b\(number)", headOid: "oid\(number)")
    }

    // MARK: - The stack

    @Test func entriesComeBottomFirstWhateverOrderGitHubSends() throws {
        let stack = try stack()
        #expect(stack.entries.map(\.number) == [43488, 43489, 43495])
        #expect(stack.base == "main")
        #expect(stack.position(of: 43489) == 2)
        #expect(stack.position(of: 1) == nil)
    }

    @Test func mergingTakesAlongTheOpenPRsBelowOnly() {
        let stack = PullRequestStack(number: 9, base: "main", entries: [
            entry(1, state: "MERGED"), entry(2), entry(3, draft: true), entry(4),
        ])
        #expect(stack.openBelow(2).isEmpty)
        #expect(stack.openBelow(4).map(\.number) == [2, 3])
        #expect(stack.mergeRange(upTo: 4).map(\.number) == [2, 3, 4])
        #expect(stack.mergeRange(upTo: 99).isEmpty)
    }

    // MARK: - Merging

    private func info(number: Int, stack: PullRequestStack?) -> MergeInfo {
        MergeInfo(
            repo: "O/R", number: number, title: "PR", body: "", headRef: "b\(number)", headOid: "oid\(number)",
            settings: RepoMergeSettings(allowed: [.squash], autoMergeAllowed: true),
            status: MergeStatus(mergeStateStatus: "BLOCKED", reviewDecision: "REVIEW_REQUIRED", baseRef: "b\(number - 1)"),
            viewerCanEnableAutoMerge: true, stack: stack)
    }

    @Test func aPRWithOpenPRsBelowMergesTheStackIntoItsBase() {
        let stack = PullRequestStack(number: 9, base: "main", entries: [entry(1, state: "MERGED"), entry(2), entry(3)])
        let top = info(number: 3, stack: stack)
        #expect(top.mergesStack)
        #expect(top.stackBelow.map(\.number) == [2])
        #expect(top.mergeBase == "main")
        // Auto-merge would land it in the branch below.
        #expect(!top.offersAutoMerge)
        let bottom = info(number: 2, stack: stack)
        #expect(!bottom.mergesStack)
        #expect(bottom.mergeBase == "b1")
        #expect(bottom.offersAutoMerge)
    }

    @Test func aDraftOrClosedPRBelowBlocksTheStackMerge() {
        let stack = PullRequestStack(number: 9, base: "main", entries: [
            entry(1, state: "MERGED"), entry(2, state: "CLOSED"), entry(3, draft: true), entry(4), entry(5, draft: true),
        ])
        #expect(MergeAssessment.stackBlockers(stack, below: 4) == [
            MergeBlocker(message: "#2 below it is closed, so the stack can't merge past it.", blocking: true),
            MergeBlocker(message: "#3 below it is a draft, and merging merges it too. Mark it ready first.", blocking: true),
        ])
        #expect(MergeAssessment.stackBlockers(stack, below: 1).isEmpty)
        #expect(MergeAssessment.stackBlockers(nil, below: 4).isEmpty)
        #expect(!info(number: 4, stack: stack).assessment.canMergeNow)
    }

    @Test func mergeQueryReadsTheStack() throws {
        let json = """
            {"data":{"repository":{"mergeCommitAllowed":false,"squashMergeAllowed":true,"rebaseMergeAllowed":false,
            "autoMergeAllowed":true,"deleteBranchOnMerge":true,"viewerDefaultMergeMethod":"SQUASH",
            "squashMergeCommitTitle":"PR_TITLE","squashMergeCommitMessage":"PR_BODY",
            "pullRequest":{"title":"Middle","body":"","url":"https://github.com/O/R/pull/43489","state":"OPEN","isDraft":false,
            "mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","reviewDecision":"APPROVED","headRefName":"gcamp/middle",
            "headRefOid":"bbb","baseRefName":"gcamp/bottom","viewerCanEnableAutoMerge":true,"autoMergeRequest":null,
            "latestReviews":{"nodes":[]},"reviewThreads":{"nodes":[]},"commits":{"totalCount":2,"nodes":[]},
            "stack":\(Self.stackJSON.replacingOccurrences(of: "MERGED", with: "OPEN"))}}}}
            """
        let info = try MergeClient.parse(Data(json.utf8), repo: "O/R", number: 43489)
        #expect(info.stackBelow.map(\.number) == [43488])
        #expect(info.mergeBase == "main")
    }

    @Test func stackMergeUsesGitHubsAsyncEndpoint() throws {
        let request = StackMergeRequest(repo: "O/R", number: 7, method: .squash)
        #expect(request.arguments == [
            "gh", "api", "--method", "PUT", "repos/O/R/pulls/7/merge-async", "-f", "merge_method=squash",
            "-f", "merge_action=default",
        ])
        #expect(request.pollArguments(uuid: "u1") == ["gh", "api", "repos/O/R/pulls/7/merge-async/u1"])
        let pending = try StackMergeResult.decode(Data(#"{"status":"pending","details":{"uuid":"u1","merge_method":"squash"}}"#.utf8))
        #expect(pending.status == .pending && pending.details?.uuid == "u1")
        let failed = try StackMergeResult.decode(Data(#"{"status":"failed","details":{"message":"Conflicts"}}"#.utf8))
        #expect(failed.status == .failed && failed.details?.message == "Conflicts")
    }

    // MARK: - The sidebar

    private func pr(_ number: Int, age: Double, stack: StackSlot? = nil, repo: String = "O/R") -> ProjectItem {
        var pr = RemotePR(
            repo: repo, number: number, title: "PR \(number)", url: URL(string: "https://github.com/\(repo)/pull/\(number)")!,
            headRef: "b\(number)", isDraft: false, section: .awaitingReview, updatedAt: Date(timeIntervalSince1970: 1_000_000 - age))
        pr.stack = stack
        return .pullRequest(pr)
    }

    @Test func aStacksPRsSitTogetherTopFirstWhereItsNewestOneIs() {
        let items = [
            pr(10, age: 1, stack: StackSlot(number: 9, position: 1, size: 3)),
            pr(20, age: 2),
            pr(12, age: 3, stack: StackSlot(number: 9, position: 3, size: 3)),
            pr(30, age: 4, stack: StackSlot(number: 9, position: 1, size: 1), repo: "O/Other"),
            pr(11, age: 5, stack: StackSlot(number: 9, position: 2, size: 3)),
        ]
        let numbers = ProjectMembership.sidebarOrder(items.reversed()).map { item -> Int in
            guard case .pullRequest(let pr) = item else { return 0 }
            return pr.number
        }
        #expect(numbers == [12, 11, 10, 20, 30])
    }

    @Test func aFreshConversationMovesTheRowsStackSlot() throws {
        let item = pr(43489, age: 0)
        guard case .pullRequest(var listed) = item else { return }
        var conversation = PRConversation(
            url: "https://github.com/O/R/pull/43489", updatedAt: .now, viewer: "me", state: "OPEN", isDraft: false,
            mergeable: "MERGEABLE")
        conversation.stack = try stack()
        listed.update(from: conversation)
        #expect(listed.stack == StackSlot(number: 43490, position: 2, size: 3))
        conversation.stack = nil
        listed.update(from: conversation)
        #expect(listed.stack == nil)
    }

    // MARK: - The header

    @Test func headerPillShowsThePositionAndTheMenuListsTopFirst() throws {
        let context = try #require(JSContext())
        context.evaluateScript("var document = { addEventListener() {}, getElementById() { return null; } };" +
            "var window = { addEventListener() {}, webkit: { messageHandlers: {} } }; var ResizeObserver = function () {};")
        let page = try #require(WebResources.text("diff.html"))
        for name in page.matches(of: /<script src="(?<name>[\w.-]+)"><\/script>/).map({ String($0.name) }) {
            context.evaluateScript(WebResources.text(name))
        }
        let conversation = try JSONEncoder().encode(["url": "https://github.com/O/R/pull/43489"])
        context.evaluateScript("""
            state.timeline = { conversation: Object.assign(\(String(decoding: conversation, as: UTF8.self)),
              { stack: \(String(decoding: try JSONEncoder().encode(stack()), as: UTF8.self)) }) };
            discussion.menu = "stack";
            """)
        let html = try #require(context.evaluateScript("stackPillHTML()")?.toString())
        #expect(html.contains("2/3"))
        #expect(html.contains("Stack #43490"))
        let order = ["Top", "Middle", "Bottom", "main"].compactMap { html.range(of: $0)?.lowerBound }
        #expect(order.count == 4 && order == order.sorted())
        #expect(html.contains(#"class="current" data-action="open-pr" data-url="https://github.com/O/R/pull/43489""#))
        #expect(context.evaluateScript("stackOpenBelow(conversationDoc())")?.toInt32() == 0)
        context.evaluateScript("state.timeline.conversation.url = 'https://github.com/O/R/pull/43495'")
        #expect(context.evaluateScript("stackOpenBelow(conversationDoc())")?.toInt32() == 1)
    }
}
