import Foundation

/// One context in a commit's `statusCheckRollup`: a check run or a commit status, by `__typename`.
struct StatusCheckContext: Decodable {
    struct Suite: Decodable {
        struct Run: Decodable {
            struct Workflow: Decodable { var name: String }
            var event: String?
            var workflow: Workflow?
        }
        struct App: Decodable { var logoUrl: String? }
        var app: App?
        var workflowRun: Run?
    }
    var __typename: String
    var name: String?
    var status: String?
    var conclusion: String?
    var detailsUrl: String?
    var checkSuite: Suite?
    var context: String?
    var state: String?
    var targetUrl: String?
    var description: String?
    var avatarUrl: String?
    var startedAt: Date?
    var completedAt: Date?
    var isRequired: Bool?

    /// A check run is pending until it completes; a commit status carries its own state.
    private var nameAndState: (name: String, state: CheckState)? {
        if __typename == "CheckRun", let name { return (name, status == "COMPLETED" ? CheckState(conclusion ?? "") : .pending) }
        guard let context, let state else { return nil }
        return (context, CheckState(state))
    }

    /// Named after its workflow too, as GitHub's checks list shows it.
    var entry: CheckEntry? {
        guard let (name, state) = nameAndState else { return nil }
        let workflow = checkSuite?.workflowRun?.workflow?.name
        return CheckEntry(
            name: workflow.map { "\($0) / \(name)" } ?? name, state: state, url: detailsUrl ?? targetUrl,
            event: checkSuite?.workflowRun?.event, required: isRequired ?? false, startedAt: startedAt,
            completedAt: completedAt, description: description, logo: checkSuite?.app?.logoUrl ?? avatarUrl)
    }

    var mergeCheck: MergeCheck? {
        nameAndState.map { MergeCheck(name: $0.name, state: $0.state, isRequired: isRequired) }
    }
}

extension RemotePR {
    /// The section and badges that follow from the PR's state on GitHub, whether search or a conversation reported it.
    mutating func applyStatus(
        isDraft: Bool, reviewDecision: String?, checks: String?, mergeable: String?, mergeStateStatus: String?,
        blockedBelow: [PullRequestStack.Entry] = []
    ) {
        self.isDraft = isDraft
        section = GitHubClient.classify(isDraft: isDraft, reviewDecision: reviewDecision, checks: checks, blockedBelow: !blockedBelow.isEmpty)
        hasConflicts = mergeable == "CONFLICTING"
        checksFailed = GitHubClient.checksFailed(checks)
        isBehind = mergeStateStatus == "BEHIND"
        status = PRStatus(reviewDecision: reviewDecision, checksState: checks, hasConflicts: hasConflicts, blockedBelow: blockedBelow)
    }
}
