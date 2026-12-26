import Foundation
import LGTMCore

/// The session and T3 thread behind a PR, which its reviews go back to.
struct T3Origin: Sendable {
    var session: ClaudeSessionLocation?
    var threadId: String?

    /// What the published trial recorded while T3 still has it, else the session found from transcripts, else, when new
    /// work goes to T3, a thread T3 linked to the PR.
    static func find(_ ref: PullRequestRef, branch: String, state: PullRequestState) async -> T3Origin {
        if let threadId = state.threadId, (try? T3SessionMap.has(threadId)) == true {
            return T3Origin(session: state.sessionId.flatMap(SessionLocator.location), threadId: threadId)
        }
        // A T3 session whose thread is gone can't be resumed, so it is no origin.
        if state.threadId == nil, let session = state.sessionId.flatMap(SessionLocator.location) {
            return T3Origin(session: session)
        }
        let session = await SessionLocator.session(ofPullRequest: ref.key, branch: branch)
        if let session, let threadId = try? T3SessionMap.threadId(ofSession: session.sessionId) {
            return T3Origin(session: session, threadId: threadId)
        }
        return T3Origin(session: session, threadId: AgentApp.preferred == .t3 ? linkedThread(of: ref) : nil)
    }

    /// The first thread T3 linked to the PR, apart from LGTM's runs that only ship it.
    private static func linkedThread(of ref: PullRequestRef) -> String? {
        let shipping = QuickActionRuns.load(in: .shared).filter { $0.action.onlyShips }.map(\.jobId)
        return (try? T3SessionMap.threads(linkedTo: ref))?.first { !shipping.contains($0) }
    }
}

extension QuickAction {
    /// Works on publishing or deploying, not on the code, so reviews don't belong in its thread.
    var onlyShips: Bool { self == .deploy || self == .smartDeploy || self == .smartPublish }
}
