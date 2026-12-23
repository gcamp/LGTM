import Foundation

/// A state the Dock badge and the menu bar count can include.
enum BadgeSource: String, CaseIterable {
    case unreadInbox, readInbox
    case toReview, waitingOnClaude
    case ciFailing, changesRequested, readyToMerge, myTurn, noReviewers, awaitingReview

    static let inbox: [BadgeSource] = [.unreadInbox, .readInbox]
    static let reviews: [BadgeSource] = [.toReview, .waitingOnClaude]
    static let pullRequests: [BadgeSource] = [.readyToMerge, .ciFailing, .changesRequested, .myTurn, .noReviewers, .awaitingReview]

    var label: String {
        switch self {
        case .unreadInbox: "Unread notifications"
        case .readInbox: "Read notifications still in the inbox"
        case .toReview: "Trials and drafts to review"
        case .waitingOnClaude: "Trials and drafts waiting on Claude"
        case .ciFailing: "CI failing"
        case .changesRequested: "Changes requested"
        case .readyToMerge: "Approved and ready to merge"
        case .myTurn: "Marked My Turn"
        case .noReviewers: "No reviewers asked"
        case .awaitingReview: "Awaiting review"
        }
    }
}

/// The states that count, stored in @AppStorage as comma-separated names; empty counts nothing.
struct BadgeSources: RawRepresentable, Equatable {
    static let standard = BadgeSources(
        [.unreadInbox, .toReview, .waitingOnClaude, .ciFailing, .changesRequested, .readyToMerge, .myTurn])

    var enabled: Set<BadgeSource>

    init(_ enabled: Set<BadgeSource>) {
        self.enabled = enabled
    }

    init(rawValue: String) {
        enabled = Set(rawValue.split(separator: ",").compactMap { BadgeSource(rawValue: String($0)) })
    }

    var rawValue: String {
        BadgeSource.allCases.filter(enabled.contains).map(\.rawValue).joined(separator: ",")
    }

    /// For a toggle's binding.
    subscript(source: BadgeSource) -> Bool {
        get { enabled.contains(source) }
        set { if newValue { enabled.insert(source) } else { enabled.remove(source) } }
    }

    func count(_ states: Set<BadgeSource>) -> Bool { !enabled.isDisjoint(with: states) }
}

extension RemotePR {
    /// The states it counts under once open for review; a draft counts as a review to do instead.
    var badgeSources: Set<BadgeSource> {
        switch section {
        case .draft: return []
        case .ciFailing: return [.ciFailing]
        case .changesRequested: return handled ? [] : [.changesRequested]
        case .readyToMerge: return [.readyToMerge]
        case .awaitingReview:
            let state: BadgeSource = myTurn ? .myTurn : .awaitingReview
            return needsReviewer ? [state, .noReviewers] : [state]
        }
    }
}

extension ReviewHub {
    /// The number on the Dock icon and in the menu bar: each row once, whatever it counts for. Snoozed ones never count.
    func badgeCount(_ sources: BadgeSources) -> Int {
        let toReview = store.localTrials.map { ReviewTarget.trial($0.id) } + store.draftsToReview.map(\.target)
        var rows = Set(toReview.filter { sources[reviewSource($0)] })
        rows.formUnion(store.remotePRs.filter { sources.count($0.badgeSources) }.map(\.target))
        if sources[.unreadInbox] { rows.formUnion(store.inboxFolding.unreadRows) }
        // Read threads on a PR's row don't show there, so only the Inbox section's count.
        let threads = store.inboxList.filter { $0.unread ? sources[.unreadInbox] : sources[.readInbox] && !$0.doneOnGitHub }
        return rows.filter { !store.isSnoozed($0) }.count + threads.count
    }

    /// Tips only refresh with the window open, so an unread reply also ends the wait.
    private func reviewSource(_ target: ReviewTarget) -> BadgeSource {
        status(for: target) == .waiting && !hasUnreadReplies(target) ? .waitingOnClaude : .toReview
    }
}
