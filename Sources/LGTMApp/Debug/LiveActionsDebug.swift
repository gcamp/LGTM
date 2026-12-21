import Foundation

/// `live-actions`: really runs every conversation action on a throwaway PR and issue in the repo LGTM_DEBUG_LIVE names,
/// through the app's own mutation layer, then closes them and deletes the scratch branches.
@MainActor
enum LiveActionsDebug {
    /// The only repo this command writes to; `run` returns before anything reads it when it's unset.
    static var repo: String { DebugEnvironment.liveActionsRepo ?? "" }
    private static let file = "lgtm-scratch.txt"

    static func run(_ command: String, app: DebugApp) async -> Bool {
        guard command == "live-actions" else { return false }
        guard DebugEnvironment.liveActionsRepo != nil else {
            print("live-actions writes to a real repo; set LGTM_DEBUG_LIVE=<owner/name> to a throwaway one to run it")
            return true
        }
        GitHubWrites.dryRun = false
        var run = LiveRun()
        do {
            try await run.setUp()
            await run.exercisePullRequest()
            await run.exerciseIssue()
        } catch {
            print("setup failed: \(error.userMessage)")
        }
        await run.cleanUp()
        run.report()
        return true
    }

    /// One run's scratch branches, PR and issue, and what passed.
    @MainActor private struct LiveRun {
        let stamp = Int(Date.now.timeIntervalSince1970)
        var base: String { "lgtm-scratch-base-\(stamp)" }
        var head: String { "lgtm-scratch-head-\(stamp)" }
        var prNumber: Int?
        var issueNumber: Int?
        var results: [(String, Bool, String)] = []

        mutating func setUp() async throws {
            let sha = try await gh(["api", "repos/\(repo)/git/ref/heads/main", "--jq", ".object.sha"])
            for branch in [base, head] {
                try await gh(["api", "-X", "POST", "repos/\(repo)/git/refs", "-f", "ref=refs/heads/\(branch)", "-f", "sha=\(sha)"])
            }
            let content = Data("one\ntwo\nthree\nfour\nfive\n".utf8).base64EncodedString()
            try await gh([
                "api", "-X", "PUT", "repos/\(repo)/contents/\(file)", "-f", "message=LGTM live test", "-f", "content=\(content)",
                "-f", "branch=\(head)",
            ])
            let pr = try await gh([
                "pr", "create", "-R", repo, "--base", base, "--head", head, "--title", "LGTM live test PR (throwaway)",
                "--body", "Opened by LGTM's live-actions debug command; closed when it ends.",
            ])
            prNumber = number(in: pr)
            let issue = try await gh([
                "issue", "create", "-R", repo, "--title", "LGTM live test issue (throwaway)",
                "--body", "Opened by LGTM's live-actions debug command; closed when it ends.",
            ])
            issueNumber = number(in: issue)
            print("PR: \(pr)\nissue: \(issue)")
        }

        // MARK: - The PR

        mutating func exercisePullRequest() async {
            guard let prNumber else { return }
            let model = ConversationModel()
            let ref = PullRequestRef(repo: repo, number: prNumber)
            await model.load(.pullRequest(ref))
            guard let start = model.conversation else { return record("load PR", false, model.errorMessage ?? "") }
            record("load PR", true, "viewer \(start.viewer), can \(start.can)")

            await check("comment", model, request("comment", body: "Live test comment")) {
                $0.items.contains { $0.kind == .comment && $0.body == "Live test comment" && !$0.pending }
            }
            let commentId = model.conversation?.items.first { $0.kind == .comment && $0.body == "Live test comment" }?.id
            await check("edit own comment", model, request("edit", id: commentId, kind: "IssueComment", body: "Edited live comment")) {
                $0.items.contains { $0.id == commentId && $0.body == "Edited live comment" }
            }
            await check("react on comment", model, request("react", id: commentId, content: "THUMBS_UP")) {
                $0.reactions(of: commentId ?? "").contains { $0.content == "THUMBS_UP" && $0.viewerHasReacted }
            }
            await check("remove reaction", model, request("react", id: commentId, content: "THUMBS_UP")) {
                !$0.reactions(of: commentId ?? "").contains { $0.viewerHasReacted }
            }
            await check("react on description", model, request("react", id: start.id, content: "ROCKET")) {
                $0.reactions.contains { $0.content == "ROCKET" && $0.viewerHasReacted }
            }
            let thread = DraftReviewThread(ReviewComment(
                id: "live", path: file, startKey: "n2", endKey: "n3", newStart: 2, newEnd: 3, lines: [], text: "Live line comment"))
            if let thread {
                await check("review with line comments (Comment)", model,
                            [.submitReview(pullRequestId: start.id, event: .comment, body: "Live review", threads: [thread])]) {
                    $0.items.flatMap(\.threads).contains { $0.path == file && $0.comments.first?.body == "Live line comment" }
                }
            }
            let threadId = model.conversation?.items.flatMap(\.threads).first { $0.path == file }?.threadId
            await check("reply in thread", model, request("reply", id: threadId, body: "Live reply")) {
                $0.items.flatMap(\.threads).flatMap(\.comments).contains { $0.body == "Live reply" }
            }
            await check("resolve thread", model, request("resolve", id: threadId)) {
                $0.items.flatMap(\.threads).filter { $0.threadId == threadId }.allSatisfy(\.isResolved)
            }
            await check("unresolve thread", model, request("unresolve", id: threadId)) {
                $0.items.flatMap(\.threads).filter { $0.threadId == threadId }.allSatisfy { !$0.isResolved }
            }
            let reply = model.conversation?.items.flatMap(\.threads).flatMap(\.comments).first { $0.body == "Live reply" }?.id
            await check("delete own review comment", model, request("delete", id: reply, kind: "PullRequestReviewComment")) {
                !$0.items.flatMap(\.threads).flatMap(\.comments).contains { $0.id == reply }
            }
            await check("delete own comment", model, request("delete", id: commentId, kind: "IssueComment")) {
                !$0.items.contains { $0.id == commentId }
            }
            await expectRefusal("approve own PR (GitHub refuses the author)", model, request("review", event: "APPROVE"))
            await check("convert to draft", model, request("draft")) { $0.isDraft }
            await check("ready for review", model, request("ready")) { !$0.isDraft }
            await check("close with comment", model, request("close", body: "Closing (live test)")) { $0.state == "CLOSED" }
            await check("reopen", model, request("reopen")) { $0.state == "OPEN" }
            await exerciseMetadata(model)
            await check("edit title and description", model,
                        [.editPullRequest(id: start.id, title: "LGTM live test PR (edited)", body: "Edited body")]) {
                $0.title == "LGTM live test PR (edited)" && $0.body == "Edited body"
            }
            let reviewers = ReviewersModel()
            reviewers.prepare(repo: repo)
            await reviewers.add(
                ReviewerCandidate(login: start.viewer, source: .search), to: .pullRequest(ref), conversation: model)
            record("request yourself as reviewer (GitHub refuses the author)", reviewers.errorMessage != nil,
                   reviewers.errorMessage ?? "GitHub accepted it")
        }

        /// A label and the viewer as assignee, added then removed.
        mutating func exerciseMetadata(_ model: ConversationModel) async {
            guard let subject = model.conversation?.id, let viewer = model.conversation?.viewer else { return }
            if let label = try? await ConversationClient.labels(repo: repo).first(where: { $0.name == "documentation" }) {
                await check("add label", model, [.addLabel(subjectId: subject, label: label)]) { $0.labels.contains { $0.id == label.id } }
                await check("remove label", model, [.removeLabel(subjectId: subject, label: label)]) { $0.labels.isEmpty }
            }
            if let me = try? await ConversationClient.assignable(repo: repo, query: viewer).first(where: { $0.login == viewer }) {
                await check("assign yourself", model, [.addAssignee(subjectId: subject, user: me)]) { $0.assignees.contains { $0.login == viewer } }
                await check("unassign yourself", model, [.removeAssignee(subjectId: subject, user: me)]) { $0.assignees.isEmpty }
            }
        }

        // MARK: - The issue

        mutating func exerciseIssue() async {
            guard let issueNumber else { return }
            let model = ConversationModel()
            await model.load(.issue(PullRequestRef(repo: repo, number: issueNumber)))
            guard let start = model.conversation else { return record("load issue", false, model.errorMessage ?? "") }
            await check("issue: comment", model, request("comment", body: "Live issue comment")) {
                $0.items.contains { $0.body == "Live issue comment" && !$0.pending }
            }
            await check("issue: react", model, request("react", id: start.id, content: "EYES")) {
                $0.reactions.contains { $0.content == "EYES" && $0.viewerHasReacted }
            }
            var notPlanned = request("close")
            notPlanned.reason = "NOT_PLANNED"
            await check("issue: close as not planned", model, notPlanned) { $0.state == "CLOSED" && $0.stateReason == "NOT_PLANNED" }
            await check("issue: reopen", model, request("reopen")) { $0.state == "OPEN" }
            await check("issue: edit title", model, [.editIssue(id: start.id, title: "LGTM live test issue (edited)", body: "Edited")]) {
                $0.title == "LGTM live test issue (edited)"
            }
            var completed = request("close", body: "Done (live test)")
            completed.reason = "COMPLETED"
            await check("issue: close with comment as completed", model, completed) {
                $0.state == "CLOSED" && $0.stateReason == "COMPLETED"
            }
        }

        // MARK: - Cleanup and report

        func cleanUp() async {
            if let prNumber { _ = try? await gh(["pr", "close", "\(prNumber)", "-R", repo]) }
            if let issueNumber { _ = try? await gh(["issue", "close", "\(issueNumber)", "-R", repo]) }
            for branch in [head, base] {
                _ = try? await gh(["api", "-X", "DELETE", "repos/\(repo)/git/refs/heads/\(branch)"])
            }
            let left = (try? await gh(["api", "repos/\(repo)/git/matching-refs/heads/lgtm-scratch-", "--jq", ".[].ref"])) ?? "?"
            print("cleanup: closed the PR and issue; scratch branches left: \(left.isEmpty ? "none" : left)")
        }

        func report() {
            for (name, passed, detail) in results {
                print("\(passed ? "PASS" : "FAIL") \(name)\(detail.isEmpty ? "" : " — \(detail)")")
            }
            print("\(results.filter(\.1).count)/\(results.count) passed")
        }

        // MARK: - Helpers

        private func request(
            _ action: String, id: String? = nil, kind: String? = nil, body: String? = nil, content: String? = nil,
            event: String? = nil
        ) -> ConversationRequest {
            ConversationRequest(action: action, id: id, kind: kind, body: body, content: content, event: event)
        }

        private mutating func check(
            _ name: String, _ model: ConversationModel, _ request: ConversationRequest, _ holds: (PRConversation) -> Bool
        ) async {
            guard let conversation = model.conversation, let mutations = request.mutations(for: conversation) else {
                return record(name, false, "not offered to the viewer")
            }
            await check(name, model, mutations, holds)
        }

        private mutating func check(
            _ name: String, _ model: ConversationModel, _ mutations: [ConversationMutation], _ holds: (PRConversation) -> Bool
        ) async {
            let ok = await model.perform(mutations)
            let confirmed = model.conversation.map(holds) ?? false
            record(name, ok && confirmed, ok ? (confirmed ? "" : "GitHub accepted it but the refetch doesn't show it") : model.actionError ?? "")
        }

        /// GitHub must refuse, and the app must surface it rather than keep the optimistic copy.
        private mutating func expectRefusal(_ name: String, _ model: ConversationModel, _ request: ConversationRequest) async {
            var allowed = model.conversation
            allowed?.can.review = true
            guard let allowed, let mutations = request.mutations(for: allowed) else { return record(name, false, "no mutation") }
            let ok = await model.perform(mutations)
            let reverted = !(model.conversation?.items.contains { $0.pending } ?? true)
            record(name, !ok && reverted, model.actionError ?? "GitHub accepted it")
            model.actionError = nil
        }

        private mutating func record(_ name: String, _ passed: Bool, _ detail: String) {
            results.append((name, passed, detail))
            print("\(passed ? "PASS" : "FAIL") \(name)")
            fflush(stdout)
        }

        private func number(in url: String) -> Int? {
            url.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "/").last.flatMap { Int($0) }
        }

        @discardableResult
        private func gh(_ args: [String]) async throws -> String {
            try await Shell.run(["gh"] + args).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}
