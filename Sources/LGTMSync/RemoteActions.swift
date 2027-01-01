import Foundation

/// Something the user did on the phone, for the Mac to run. Sealed, so the relay can neither read nor forge one.
public struct RemoteAction: Codable, Hashable, Sendable, Identifiable {
    /// The page's request on the GitHub conversation, as `ConversationRequest` reads it on the Mac.
    public struct ConversationRequest: Codable, Hashable, Sendable {
        public var action: String
        public var id: String?
        public var kind: String?
        public var body: String?
        public var content: String?
        public var event: String?
        public var reason: String?

        public init(
            action: String, id: String? = nil, kind: String? = nil, body: String? = nil, content: String? = nil,
            event: String? = nil, reason: String? = nil
        ) {
            self.action = action
            self.id = id
            self.kind = kind
            self.body = body
            self.content = content
            self.event = event
            self.reason = reason
        }
    }

    /// The phone names a new group, so it can show it before the Mac answers.
    public enum GroupEdit: Codable, Hashable, Sendable {
        case create(id: ReviewGroup.ID, name: String, members: [RemoteTarget])
        case add(id: ReviewGroup.ID, members: [RemoteTarget])
        case remove(members: [RemoteTarget])
        case rename(id: ReviewGroup.ID, name: String)
        case ungroup(id: ReviewGroup.ID)
    }

    /// Runs only if the group still holds `members`, and only `publishing` still need publishing, at those heads.
    public struct SmartPublish: Codable, Hashable, Sendable {
        public struct Branch: Codable, Hashable, Sendable {
            public var target: RemoteTarget
            public var headSha: String?

            public init(target: RemoteTarget, headSha: String?) {
                self.target = target
                self.headSha = headSha
            }
        }

        public var group: ReviewGroup.ID
        public var members: [RemoteTarget]
        public var publishing: [Branch]
        public var instructions: String
        /// Skips Claude's cleanup of what they say, once it failed; nil from a phone that doesn't know it.
        public var asIs: Bool?

        public init(
            group: ReviewGroup.ID, members: [RemoteTarget], publishing: [Branch], instructions: String, asIs: Bool? = nil
        ) {
            self.group = group
            self.members = members
            self.publishing = publishing
            self.instructions = instructions
            self.asIs = asIs
        }
    }

    /// Runs only if `deploying` are still what is ready in the group, at those heads.
    public struct SmartDeploy: Codable, Hashable, Sendable {
        public var group: ReviewGroup.ID
        public var deploying: [SmartPublish.Branch]
        public var instructions: String

        public init(group: ReviewGroup.ID, deploying: [SmartPublish.Branch], instructions: String) {
            self.group = group
            self.deploying = deploying
            self.instructions = instructions
        }
    }

    /// A thread on a project rather than on one of its reviews.
    public struct StartThread: Codable, Hashable, Sendable {
        public var project: String
        /// The `Checkout` it starts in, by path; the Mac takes only one it offered.
        public var checkout: String
        public var instructions: String

        public init(project: String, checkout: String, instructions: String) {
            self.project = project
            self.checkout = checkout
            self.instructions = instructions
        }
    }

    public enum Kind: Codable, Hashable, Sendable {
        /// Approves at the head the phone saw.
        case approve(body: String)
        /// Merges, or turns auto-merge on, only if the head is still the one the phone saw.
        case merge(auto: Bool)
        case conversation(ConversationRequest)
        /// The page's comments (pending ones go out) and an overall note, to Claude or as a GitHub review.
        case sendReview(comments: [JSONValue], overall: String, toGitHub: Bool)
        /// A reply in one of Claude's threads, or a message in `overallThread`, which needs none before it.
        case reply(thread: String, text: String)
        case snooze(until: Date)
        case unsnooze
        /// Snoozes a project with every review in it.
        case snoozeProject(id: String, until: Date)
        case unsnoozeProject(id: String)
        case setHandled(Bool)
        case setMyTurn(Bool)
        /// Marks a GitHub notification thread done.
        case markDone(thread: String)
        case createProject(suggestion: String, members: [String], name: String)
        case dismissSuggestion(id: String)
        case group(GroupEdit)
        /// Publishes a group's trials and drafts, then has Claude link all its PRs.
        case smartPublish(SmartPublish)
        /// Has Claude deploy a group's ready PRs in the order they need.
        case smartDeploy(SmartDeploy)
        case startThread(StartThread)
        /// A `QuickAction` raw value, e.g. "fixCI".
        case quickAction(String)
        /// The phone opened the review: marks it read as opening it on the Mac does.
        case markRead
        /// Pushes a trial and opens its PR, or marks a draft ready, only if the head is still the one the phone saw. Claude
        /// cleans up what it says first; if it can't, nothing goes out.
        case publish
        /// The same without Claude's cleanup.
        case publishAsIs
        /// Takes a trial out of LGTM. Its branch and worktree go too only if asked, and only at the head the phone saw.
        case discard(deletingBranch: Bool)
        /// Asks, re-asks or stops asking someone for a review; a trial or draft holds the pick until it is published.
        case reviewer(ReviewerChange)
    }

    /// The `reply` thread of the review's main conversation; `ReviewModel.overallThreadID` on the Mac.
    public static let overallThread = "overall"

    public var id: UUID
    public var createdAt: Date
    /// The review's key on the Mac; empty for an inbox thread.
    public var review: String
    public var target: RemoteTarget?
    /// The head the phone saw when the user acted.
    public var headSha: String?
    public var kind: Kind

    public init(
        id: UUID = UUID(), createdAt: Date = .now, review: String, target: RemoteTarget?, headSha: String?, kind: Kind
    ) {
        self.id = id
        self.createdAt = createdAt
        self.review = review
        self.target = target
        self.headSha = headSha
        self.kind = kind
    }

    /// How the phone lists it while it waits: "Approve", "Merge", "Reply"…
    public var title: String {
        switch kind {
        case .approve: "Approve"
        case .merge(let auto): auto ? "Enable auto-merge" : "Merge"
        case .conversation(let request):
            switch request.action {
            case "comment": "Comment"
            case "reply": "Reply"
            case "resolve": "Resolve conversation"
            case "unresolve": "Unresolve conversation"
            case "react": "React"
            case "review": request.event == "APPROVE" ? "Approve" : "Review"
            case "close": "Close"
            case "reopen": "Reopen"
            case "ready": "Mark ready for review"
            case "draft": "Convert to draft"
            default: request.action.capitalized
            }
        case .sendReview(_, _, let toGitHub): toGitHub ? "Submit review on GitHub" : "Send review to Claude"
        case .reply(let thread, _): thread == Self.overallThread ? "Message Claude" : "Reply to Claude"
        case .snooze: "Snooze"
        case .unsnooze: "Unsnooze"
        case .snoozeProject: "Snooze project"
        case .unsnoozeProject: "Unsnooze project"
        case .setHandled(let handled): handled ? "Mark as handled" : "Unmark as handled"
        case .setMyTurn(let myTurn): myTurn ? "Mark as my turn" : "Unmark as my turn"
        case .markDone: "Mark as done"
        case .createProject: "Create project"
        case .dismissSuggestion: "Dismiss suggestion"
        case .group(let edit):
            switch edit {
            case .create: "Create group"
            case .add: "Add to group"
            case .remove: "Remove from group"
            case .rename: "Rename group"
            case .ungroup: "Ungroup"
            }
        case .smartPublish: "Smart Publish"
        case .smartDeploy: "Smart Deploy"
        case .startThread: "New Thread"
        case .quickAction(let action): Self.quickActionTitles[action] ?? action
        case .markRead: "Mark as read"
        case .publish: "Publish"
        case .publishAsIs: "Publish As Is"
        case .discard(let deletingBranch): deletingBranch ? "Discard and delete branch" : "Discard, keep branch"
        case .reviewer(.add(let actor)): "Add \(actor.login) as Reviewer"
        case .reviewer(.remove(let login)): "Remove \(login) as Reviewer"
        case .reviewer(.rerequest(let login)): "Re-request Review from \(login)"
        }
    }

    /// The Mac's titles for the quick actions the phone can start, by raw value.
    public static let quickActionTitles = [
        "fixCI": "Fix CI", "addressReviews": "Address Review Comments", "updateBase": "Update with Base Branch",
        "rebase": "Rebase and Fix Conflicts", "deploy": "Deploy",
    ]

    /// Whether it publishes a review, or `group`'s: once one failed, the phone offers to publish as is.
    public func publishes(group: ReviewGroup.ID? = nil) -> Bool {
        switch kind {
        case .publish, .publishAsIs: group == nil
        case .smartPublish(let request): request.group == group
        default: false
        }
    }

    /// Bookkeeping the phone sends on its own, kept out of its action list and the Mac's "actions ran" ping.
    public var isReadMark: Bool {
        if case .markRead = kind { return true }
        return false
    }
}

/// What came of an action on the Mac.
public struct RemoteActionResult: Codable, Hashable, Sendable {
    public enum Outcome: String, Codable, Sendable {
        case done
        case failed
        /// Not run: the branch moved, or the action no longer applies.
        case refused
    }

    public var id: UUID
    public var outcome: Outcome
    public var message: String
    public var finishedAt: Date

    public init(id: UUID, outcome: Outcome, message: String, finishedAt: Date = .now) {
        self.id = id
        self.outcome = outcome
        self.message = message
        self.finishedAt = finishedAt
    }
}
