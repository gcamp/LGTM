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

    private func entry(_ number: Int, state: String = "OPEN", draft: Bool = false, decision: String? = nil) -> PullRequestStack.Entry {
        .init(number: number, title: "PR \(number)", state: state, isDraft: draft, url: "https://github.com/O/R/pull/\(number)",
              headRef: "b\(number)", headOid: "oid\(number)",
              blocker: .init(state: state, isDraft: draft, mergeable: nil, mergeStateStatus: nil, reviewDecision: decision))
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

    // MARK: - Blocked from below

    /// Transit-Site#2003 as GitHub reported it: approved and CLEAN against the branch below, over two unapproved PRs.
    private func blockedConversation(belowApproved: Bool = false) throws -> PRConversation {
        func node(_ position: Int, _ number: Int, _ decision: String, _ state: String) -> String {
            """
            {"position":\(position),"pullRequest":{"number":\(number),"title":"PR \(number)","state":"OPEN","isDraft":false,
            "url":"https://github.com/O/R/pull/\(number)","headRefName":"b\(number)","headRefOid":"o\(number)",
            "mergeable":"MERGEABLE","mergeStateStatus":"\(state)","reviewDecision":"\(decision)"}}
            """
        }
        let below = belowApproved ? ("APPROVED", "CLEAN") : ("REVIEW_REQUIRED", "BLOCKED")
        let nodes = [
            node(1, 1998, below.0, below.1), node(2, 2001, below.0, below.1), node(3, 2003, "APPROVED", "CLEAN"),
            node(4, 2004, "REVIEW_REQUIRED", "BLOCKED"),
        ]
        var conversation = PRConversation(
            url: "https://github.com/O/R/pull/2003", updatedAt: .now, viewer: "me", state: "OPEN", isDraft: false,
            mergeable: "MERGEABLE", mergeStateStatus: "CLEAN", reviewDecision: "APPROVED")
        conversation.viewerDidAuthor = true
        conversation.can.merge = true
        conversation.stack = try stack(#"{"number":9,"baseRefName":"main","entries":{"nodes":[\#(nodes.joined(separator: ","))]}}"#)
        return conversation
    }

    @Test func aBlockerIsWhatKeepsGitHubFromMergingThePR() {
        func blocker(_ merge: String?, _ decision: String? = nil, mergeable: String = "MERGEABLE", state: String = "OPEN") -> PullRequestStack.Blocker? {
            .init(state: state, isDraft: false, mergeable: mergeable, mergeStateStatus: merge, reviewDecision: decision)
        }
        #expect(blocker("CLEAN", "APPROVED") == nil)
        #expect(blocker("UNSTABLE") == nil && blocker("UNKNOWN") == nil)
        #expect(blocker("BLOCKED", "REVIEW_REQUIRED") == .approvalRequired)
        #expect(blocker("BLOCKED", "CHANGES_REQUESTED") == .changesRequested)
        #expect(blocker("BLOCKED", "APPROVED") == .protected)
        #expect(blocker("BEHIND", "APPROVED") == .behind)
        #expect(blocker("DIRTY") == .conflicts && blocker("UNKNOWN", mergeable: "CONFLICTING") == .conflicts)
        #expect(blocker("BLOCKED", "REVIEW_REQUIRED", state: "MERGED") == nil)
    }

    @Test func anApprovedPROverUnapprovedOnesIsNotReady() throws {
        guard case .pullRequest(var listed) = pr(2003, age: 0) else { return }
        listed.update(from: try blockedConversation())
        #expect(listed.section == .awaitingReview && !listed.isReadyToDeploy)
        #expect(listed.statusTitle == "Blocked by #1998, #2001")
        #expect(listed.deployBlocker == "Blocked by #1998, #2001")
        // The poll's status differs once those below are approved, which refetches the page.
        let ready = try blockedConversation(belowApproved: true)
        #expect(try listed.status == blockedConversation().status && listed.status != ready.status)
        listed.update(from: ready)
        #expect(listed.section == .readyToMerge && listed.statusTitle == "Ready to merge")
    }

    @Test func aStatusCachedByAnOlderBuildStillReads() throws {
        let cached = Data(#"{"reviewDecision":"APPROVED","hasConflicts":false}"#.utf8)
        let status = try JSONDecoder().decode(PRStatus.self, from: cached)
        #expect(status == PRStatus(reviewDecision: "APPROVED", checksState: nil, hasConflicts: false, blockedBelow: []))
    }

    @MainActor @Test func deployWaitsForThePRsBelowOnBothDevices() throws {
        let blocked = ReviewWork(conversation: try blockedConversation(), handleable: false)
        #expect(blocked.suggestions.isEmpty && !blocked.isShown)
        #expect(AppActionPerformer.notDeployable(blocked) == "Blocked by #1998, #2001 below it in its stack")
        let ready = ReviewWork(conversation: try blockedConversation(belowApproved: true), handleable: false)
        #expect(ready.suggestions == [.deploy] && AppActionPerformer.notDeployable(ready) == nil)
    }

    @Test func theMergeSheetNamesTheUnapprovedPRsBelow() throws {
        var info = info(number: 2003, stack: try blockedConversation().stack)
        info.status = MergeStatus(mergeable: "MERGEABLE", mergeStateStatus: "CLEAN", reviewDecision: "APPROVED", approvals: 1)
        #expect(info.assessment.blockers.map(\.message) == [1998, 2001].map {
            "#\($0) below it still needs an approval, and merging merges it too."
        })
        #expect(!info.assessment.canMergeNow)
        info.stack = try blockedConversation(belowApproved: true).stack
        #expect(info.assessment.canMergeNow)
    }

    /// Both devices show this page; `phone` marks it as the iPhone app does.
    @Test func thePageOffersTheMergeOnlyOnceThePRsBelowAreReady() throws {
        func box(_ conversation: PRConversation, phone: Bool = false) throws -> String {
            let context = try page(phone: phone)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .millisecondsSince1970
            context.evaluateScript("state.timeline = { conversation: \(String(decoding: try encoder.encode(conversation), as: UTF8.self)) };")
            return try #require(context.evaluateScript("readinessHTML()")?.toString())
        }
        let blocked = try box(blockedConversation())
        #expect(blocked.contains("Blocked by a downstack pull request"))
        #expect(blocked.contains(#"data-action="open-pr" data-url="https://github.com/O/R/pull/1998""#) && blocked.contains("#2001"))
        #expect(!blocked.contains("Ready to merge") && !blocked.contains("pull requests…"))
        // The sheet it opens says why, and only the Mac has one.
        #expect(blocked.contains("View merge status"))
        #expect(try !box(blockedConversation(), phone: true).contains("pr-merge"))
        let ready = try box(blockedConversation(belowApproved: true))
        #expect(ready.contains("Ready to merge") && ready.contains("Merge 3 pull requests…"))
    }

    @Test func theApprovalStillRequiredStandsForThoseAsked() throws {
        let context = try page()
        func cell(_ decision: String, _ verdicts: [String]) throws -> String {
            let reviewers = verdicts.map { "{ verdict: '\($0)', reviewer: { login: 'r' } }" }.joined(separator: ",")
            return try #require(context.evaluateScript("approvalsCellHTML({ reviewDecision: '\(decision)', reviewers: [\(reviewers)] })")?.toString())
        }
        // Transit-Site#2004 and #2003 on GitHub.
        let required = try cell("REVIEW_REQUIRED", ["REQUESTED", "REQUESTED"])
        #expect(required.contains("1 still required") && !required.contains("pending"))
        #expect(try cell("APPROVED", ["APPROVED", "REQUESTED"]).contains("1 pending"))
        #expect(context.evaluateScript("checksCellHTML({ checks: [] })")?.toString().contains(#"class="empty""#) == true)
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

    /// The page's scripts, without a page.
    private func page(phone: Bool = false) throws -> JSContext {
        let context = try #require(JSContext())
        context.evaluateScript("var document = { documentElement: { classList: { contains() { return \(phone); } } }, addEventListener() {}, getElementById() { return null; } };" +
            "var window = { addEventListener() {}, webkit: { messageHandlers: {} } }; var ResizeObserver = function () {};")
        let page = try #require(WebResources.text("diff.html"))
        for name in page.matches(of: /<script src="(?<name>[\w.-]+)"><\/script>/).map({ String($0.name) }) {
            context.evaluateScript(WebResources.text(name))
        }
        return context
    }

    @Test func headerPillShowsThePositionAndTheMenuListsTopFirst() throws {
        let context = try page()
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
