import Foundation

/// A status the sidebar can filter reviews and PRs by. Shared so the phone filters its copy of the list the same way.
public enum SidebarStatus: String, CaseIterable, Hashable, Sendable {
    case unread, notReviewed, waitingOnClaude, claudeReplied, newCommits, quickActionRunning, draft, ciFailing, changesRequested, handled,
         awaitingReview, myTurn, readyToMerge, snoozed

    /// By whose move it is. A draft is the user's to review and publish, as a trial is.
    public static let clusters: [(title: String, statuses: [SidebarStatus])] = [
        ("You", [.unread, .notReviewed, .draft, .claudeReplied, .newCommits, .ciFailing, .changesRequested, .myTurn, .readyToMerge]),
        ("Claude", [.waitingOnClaude, .quickActionRunning]),
        ("Others", [.awaitingReview, .handled, .snoozed]),
    ]

    public var title: String {
        switch self {
        case .unread: "Unread"
        case .notReviewed: "Not Reviewed"
        case .waitingOnClaude: "Waiting on Claude"
        case .claudeReplied: "Claude Replied"
        case .newCommits: "New Commits"
        case .quickActionRunning: "Quick Action Running"
        case .draft: "Draft"
        case .ciFailing: "CI Failing"
        case .changesRequested: "Changes Requested"
        case .handled: "Handled"
        case .awaitingReview: "Awaiting Review"
        case .myTurn: "My Turn"
        case .readyToMerge: "Ready to Merge"
        case .snoozed: "Snoozed"
        }
    }

    /// A snoozed item is only snoozed, save for these.
    public static let keptWhileSnoozed: Set<SidebarStatus> = [.unread, .quickActionRunning]

    /// The Needs Me preset: reviews to do and PRs waiting on the user.
    public static let needsMe: Set<SidebarStatus> = [.notReviewed, .claudeReplied, .newCommits, .ciFailing, .changesRequested, .myTurn, .readyToMerge]

    /// The Needs Me Now preset: PRs only the user can move, without the reviews to do. My Turn covers PRs nobody was asked to review.
    public static let needsMeNow: Set<SidebarStatus> = [.ciFailing, .changesRequested, .myTurn, .readyToMerge]
}
