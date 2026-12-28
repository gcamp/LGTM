import Foundation
import Observation

/// The two views of a review, like GitHub's tabs: the PR's conversation, or the diff with its comments.
enum ReviewPane: String, CaseIterable, Identifiable, Sendable {
    case conversation, changes

    var id: String { rawValue }

    var title: String {
        switch self {
        case .conversation: "Conversation"
        case .changes: "Changes"
        }
    }

    /// A local trial isn't a PR yet, so it opens on its diff; every GitHub PR, draft or not, on its conversation.
    static func defaultPane(for target: ReviewTarget) -> ReviewPane {
        switch target {
        case .trial: .changes
        case .pullRequest: .conversation
        }
    }

    /// The user's pick for this review if any, else the default; always Changes when there is no PR to talk about.
    static func resolve(for target: ReviewTarget, hasConversation: Bool, chosen: ReviewPane?) -> ReviewPane {
        guard hasConversation else { return .changes }
        return chosen ?? defaultPane(for: target)
    }
}

/// Someone an `@` in a comment box can suggest.
struct MentionCandidate: Encodable, Hashable, Sendable {
    var login: String
    var name: String?
    var avatarURL: String?
}

/// An issue or pull request a `#` in a comment box can suggest; `state` is open, draft, merged, closed, completed or not-planned.
struct IssueCandidate: Encodable, Hashable, Sendable {
    var number: Int
    var title: String
    var state: String
    var isIssue: Bool
}

/// A GitHub emoji shortcode: a unicode `glyph`, or for GitHub's own custom emoji only its image.
struct EmojiCandidate: Encodable, Hashable, Sendable {
    var name: String
    var glyph: String?
    var imageURL: String?
}

/// One emoji's reactions on a comment or description; only those with a count are kept.
struct ReactionGroup: Codable, Hashable, Sendable {
    /// GitHub's `ReactionContent` values, in the order its picker shows them.
    static let contents = ["THUMBS_UP", "THUMBS_DOWN", "LAUGH", "HOORAY", "CONFUSED", "HEART", "ROCKET", "EYES"]

    var content: String
    var count: Int
    var viewerHasReacted: Bool
    var reactors: [String] = []     // logins of the first few, for the chip's tooltip
}

/// What GitHub lets the viewer do to one comment, review or description, from its `viewerCan*` fields.
struct CommentAbilities: Codable, Hashable, Sendable {
    var update = false
    var delete = false
    var react = false
}

struct ConversationComment: Codable, Hashable, Sendable {
    var id: String
    var author: GitHubActor
    var body: String
    var at: Date
    var url: String?
    var can = CommentAbilities()
    var reactions: [ReactionGroup] = []
    var bodyHTML: String?           // GitHub's rendering of `body`, dropped when the body changes here
}

/// What GitHub lets the viewer do to a review thread.
struct ThreadAbilities: Codable, Hashable, Sendable {
    var reply = false
    var resolve = false
    var unresolve = false
}

/// An inline review thread, or the part of one a single review added.
struct ConversationThread: Codable, Hashable, Sendable {
    var id: String
    var threadId = ""               // GitHub's id for the whole thread, which replies and resolving take
    var can = ThreadAbilities()
    var path: String
    var line: Int?
    var startLine: Int?             // where a multi-line comment starts
    var isResolved: Bool
    var resolvedBy: String?         // the login that resolved it
    var isOutdated: Bool
    var hunk: [String]          // the last lines of the diff hunk, ending at the commented line
    var comments: [ConversationComment]
    /// Set when the comments reply to a thread another review started: its first comment, for context.
    var replyTo: ConversationComment?
}

struct CommitEntry: Codable, Hashable, Sendable {
    var oid: String
    var headline: String
    var url: String?
    var at: Date
}

/// One entry of the PR's timeline.
struct TimelineItem: Codable, Hashable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable {
        case review, comment, threadComments, commits
        case reviewRequested, readyForReview, convertedToDraft, merged, closed, reopened, forcePushed, labeled
    }

    var id: String
    var kind: Kind
    var at: Date
    var actor: GitHubActor?
    var url: String?
    var body = ""
    var bodyHTML: String?
    var verdict: String?                        // a review's `GitHubClient.verdict`
    var threads: [ConversationThread] = []
    var commits: [CommitEntry] = []             // newest first
    var detail: String?                         // the reviewer requested, the label, "abc1234 → def5678"
    var color: String?                          // a label's hex color
    var can = CommentAbilities()                // a comment's or review's
    var reactions: [ReactionGroup] = []
    var pending = false                         // added by the viewer and not yet confirmed by a refetch
}

enum CheckState: String, Codable, Sendable, Comparable {
    case failed, pending, passed, skipped

    /// Check runs report `conclusion` once completed, status contexts a `state`.
    init(_ value: String) {
        switch value {
        case "SUCCESS": self = .passed
        case "FAILURE", "ERROR", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "STARTUP_FAILURE": self = .failed
        case "SKIPPED", "NEUTRAL", "STALE": self = .skipped
        default: self = .pending
        }
    }

    private var order: Int {
        switch self {
        case .failed: 0
        case .pending: 1
        case .passed: 2
        case .skipped: 3
        }
    }

    static func < (lhs: CheckState, rhs: CheckState) -> Bool { lhs.order < rhs.order }
}

struct CheckEntry: Codable, Hashable, Sendable {
    var name: String
    var state: CheckState
    var url: String?
    var event: String?          // what triggered a workflow run: pull_request, push…
    var required = false
    var startedAt: Date?
    var completedAt: Date?
    var description: String?    // a commit status's own line
    var logo: String?           // the app's logo, or the status's avatar
}

struct PRLabel: Codable, Hashable, Sendable {
    var name: String
    var color: String
    var id: String? = nil
    var description: String? = nil
}

/// What GitHub lets the viewer do to the PR or issue itself.
struct ViewerAbilities: Codable, Hashable, Sendable {
    var update = false              // title, description, draft state
    var react = false
    var comment = false
    var close = false
    var reopen = false
    var label = false
    var assign = false
    var merge = false               // write access to the repo
    var review = false              // a PR the viewer didn't open
    var requestReviewers = false    // triage access to the repo

    /// `viewerPermission` values that can push, and so merge.
    static func canWrite(_ permission: String?) -> Bool {
        ["ADMIN", "MAINTAIN", "WRITE"].contains(permission ?? "")
    }

    /// `viewerPermission` values that can ask for reviews; a PR's author with only read access can't.
    static func canRequestReviewers(_ permission: String?) -> Bool {
        permission == "TRIAGE" || canWrite(permission)
    }
}

/// What GitHub knows about a PR's discussion: the timeline newest first, plus the summary the inspector shows. An
/// issue's discussion fills the same shape, with no checks, reviews or merge state.
struct PRConversation: Codable, Hashable, Sendable {
    var url: String
    var updatedAt: Date
    var viewer: String
    var id = ""                     // the node id mutations take
    var viewerAvatarURL: String?
    var can = ViewerAbilities()
    var viewerDidAuthor = false
    var reactions: [ReactionGroup] = []
    var assignees: [GitHubActor] = []
    var state: String               // OPEN, MERGED or CLOSED
    var isDraft: Bool
    var isIssue = false
    var stateReason: String?        // an issue's COMPLETED, NOT_PLANNED or REOPENED
    var title = ""
    var body = ""
    var bodyHTML: String?
    var headRef: String?
    var baseRef: String?
    var mergeable: String           // MERGEABLE, CONFLICTING or UNKNOWN
    var mergeStateStatus: String?
    var reviewDecision: String?
    var author: GitHubActor?
    var createdAt: Date?
    var labels: [PRLabel] = []
    var reviewers: [ReviewerVerdict] = []
    var checksState: String?
    var checks: [CheckEntry] = []   // failing first
    var items: [TimelineItem] = []  // newest first
    var unresolvedThreads = 0
    var stack: PullRequestStack?

    var hasChangesRequested: Bool { reviewDecision == "CHANGES_REQUESTED" }
    var checksFailing: Bool { GitHubClient.checksFailed(checksState) }
    var status: PRStatus {
        PRStatus(reviewDecision: reviewDecision, checksState: checksState, hasConflicts: mergeable == "CONFLICTING", blockedBelow: blockedBelow)
    }
    /// The PRs below it in its stack that keep it from merging.
    var blockedBelow: [PullRequestStack.Entry] {
        guard let stack, let ref = PullRequestRef.parse(url) else { return [] }
        return stack.blocked(below: ref.number)
    }
    var hasNoReviewers: Bool {
        can.requestReviewers && reviewers.allSatisfy { $0.reviewer.isBot || $0.reviewer.login == author?.login }
    }
    /// An open PR nobody was asked to review, though the viewer could ask someone.
    var needsReviewer: Bool { !isIssue && state == "OPEN" && !isDraft && hasNoReviewers }
}

/// What the page's timeline shows for one review; dates go to the page as milliseconds.
struct ConversationDocument: Encodable, Equatable {
    var key: String
    var conversation: PRConversation?
    var seenBefore: Date?           // items after this, by others, get the unseen dot
    var loading: Bool
    var error: String?
}

/// Visiting a review's conversation: a new review, or switching to the Conversation view.
struct ConversationVisit: Equatable {
    var ref: PullRequestRef?
    var pane: ReviewPane
}

/// What a conversation is about: the PR or issue it is fetched from.
enum ConversationSubject: Hashable, Sendable {
    case pullRequest(PullRequestRef)
    case issue(PullRequestRef)

    var ref: PullRequestRef {
        switch self {
        case .pullRequest(let ref), .issue(let ref): ref
        }
    }

    @concurrent func fetch() async throws -> PRConversation {
        switch self {
        case .pullRequest(let ref): try await ConversationClient.fetch(ref)
        case .issue(let ref): try await ConversationClient.fetchIssue(repo: ref.repo, number: ref.number)
        }
    }
}

/// Changes shown before GitHub confirmed them. A fetch that started before a change landed can't show it, so the
/// change goes back on top of that fetch instead of disappearing until the next one.
struct UnconfirmedChanges {
    private struct Change {
        var id: Int
        var subject: ConversationSubject?
        var mutations: [ConversationMutation]
        var landedAtFetch: Int?     // the number of fetches started when GitHub accepted it
    }

    private var changes: [Change] = []
    private var lastId = 0

    mutating func begin(_ mutations: [ConversationMutation], on subject: ConversationSubject?) -> Int {
        lastId += 1
        changes.append(Change(id: lastId, subject: subject, mutations: mutations))
        return lastId
    }

    mutating func landed(_ id: Int, fetchesStarted: Int) {
        if let index = changes.firstIndex(where: { $0.id == id }) { changes[index].landedAtFetch = fetchesStarted }
    }

    mutating func drop(_ id: Int) {
        changes.removeAll { $0.id == id }
    }

    /// `fetched`, the `fetch`th fetch of `subject`, with the changes it can't include yet; forgets those it does.
    mutating func settle(_ fetched: PRConversation, fetch: Int, of subject: ConversationSubject) -> PRConversation {
        changes.removeAll { $0.subject == subject && $0.landedAtFetch.map { $0 < fetch } ?? false }
        var conversation = fetched
        for change in changes where change.subject == subject {
            for mutation in change.mutations { conversation = conversation.applying(mutation) }
        }
        return conversation
    }
}

/// A PR's or issue's GitHub conversation: fetched on selection, kept until the PR list reports a newer update, and
/// changed through `perform`.
@MainActor
@Observable
final class ConversationModel {
    private(set) var conversation: PRConversation? {
        didSet { if let conversation, conversation != oldValue, !isRestored { onUpdate?(conversation) } }
    }
    /// The copy comes from the launch cache and GitHub hasn't been asked since: older than the PR list, maybe.
    @ObservationIgnored private var isRestored = false
    /// Each new copy, optimistic ones included, so the PR list can show it before search catches up.
    @ObservationIgnored var onUpdate: (@MainActor (PRConversation) -> Void)?
    private(set) var isLoading = false
    /// Who started the running load, and who fetched the copy shown, for the wait telemetry.
    @ObservationIgnored private(set) var loadingFor: GitHubWork.Purpose?
    @ObservationIgnored private(set) var loadedBy: GitHubWork.Purpose?
    private(set) var errorMessage: String?
    /// The last change GitHub refused, for the banner over the page.
    var actionError: String?
    /// When the user last looked at this conversation before the current visit.
    private(set) var seenBefore: Date?
    private(set) var subject: ConversationSubject?
    @ObservationIgnored private var unconfirmed = UnconfirmedChanges()
    @ObservationIgnored private var fetchesStarted = 0
    /// A load asked for while one runs; the running one fetches again so the newer state isn't lost.
    @ObservationIgnored private var refetchRequested = false
    @ObservationIgnored private var waiters: [CheckedContinuation<Void, Never>] = []
    /// When the fetch behind `conversation` started; the copy has every change made before then.
    @ObservationIgnored private var fetchedAt: Date?
    /// When the last fetch started: one still running needs no second one for an update made before then.
    @ObservationIgnored private var loadStarted: Date?
    /// The listed status the next fetch answers, then the one the copy shown answered. Each is fetched for only once,
    /// so a poll that lags behind the conversation can't have it fetched over and over.
    @ObservationIgnored private var requestedStatus: PRStatus?
    @ObservationIgnored private var answeredStatus: PRStatus?
    @ObservationIgnored private let fetcher: @Sendable (ConversationSubject) async throws -> PRConversation

    init(fetcher: @escaping @Sendable (ConversationSubject) async throws -> PRConversation = { try await $0.fetch() }) {
        self.fetcher = fetcher
    }

    func load(_ ref: PullRequestRef) async {
        await load(.pullRequest(ref))
    }

    func load(_ subject: ConversationSubject) async {
        self.subject = subject
        guard !isLoading else {
            // Returns once the running load has fetched again, so the caller sees what it just changed.
            refetchRequested = true
            await withCheckedContinuation { waiters.append($0) }
            return
        }
        isLoading = true
        let purpose = GitHubWork.purpose
        loadingFor = purpose
        defer {
            isLoading = false
            loadingFor = nil
            for waiter in waiters { waiter.resume() }
            waiters = []
        }
        repeat {
            refetchRequested = false
            guard let subject = self.subject else { return }
            fetchesStarted += 1
            let fetch = fetchesStarted
            let started = Date.now
            loadStarted = started
            let status = requestedStatus
            requestedStatus = nil
            do {
                let fetched = try await GitHubWork.$surface.withValue(.conversation) { try await fetcher(subject) }
                guard subject == self.subject else { continue }
                isRestored = false
                conversation = unconfirmed.settle(fetched, fetch: fetch, of: subject)
                fetchedAt = started
                answeredStatus = status
                Task { await ConversationCache.save(.init(conversation: fetched, fetchedAt: started), for: subject) }
                loadedBy = purpose
                errorMessage = nil
            } catch {
                errorMessage = error.userMessage
            }
        } while refetchRequested
    }

    func reload() async {
        if let subject { await load(subject) }
    }

    /// Fetches unless the cached copy already has the update made at `updatedAt` and the `status` the PR list shows.
    func loadIfStale(_ ref: PullRequestRef, updatedAt: Date?, status: PRStatus? = nil) async {
        await loadIfStale(.pullRequest(ref), updatedAt: updatedAt, status: status)
    }

    func loadIfStale(_ subject: ConversationSubject, updatedAt: Date?, status: PRStatus? = nil) async {
        if conversation == nil { await restore(subject) }
        while isLoading, self.subject == subject, let loadStarted, updatedAt.map({ $0 <= loadStarted }) ?? true {
            await withCheckedContinuation { waiters.append($0) }
            // That load may have started before the status changed.
            if errorMessage != nil || has(status) { return }
        }
        // CI can move without the PR's date, so a restored copy is fetched again the first time the user sees it.
        if self.subject == subject, isCurrent(asOf: updatedAt, status: status), !isRestored || GitHubWork.purpose != .view { return }
        requestedStatus = status
        await load(subject)
    }

    /// Shows the last launch's copy until GitHub answers.
    private func restore(_ subject: ConversationSubject) async {
        guard let cached = await ConversationCache.load(subject), conversation == nil,
              self.subject == nil || self.subject == subject else { return }
        self.subject = subject
        isRestored = true
        fetchedAt = cached.fetchedAt
        conversation = cached.conversation
    }

    /// A notification's `updatedAt` is ~20 s after the PR's own, so a copy fetched since it is current too.
    func isCurrent(asOf updatedAt: Date?, status: PRStatus? = nil) -> Bool {
        guard let conversation, has(status) else { return false }
        guard let updatedAt else { return true }
        return updatedAt <= conversation.updatedAt || fetchedAt.map { updatedAt <= $0 } ?? false
    }

    /// Whether the copy shows the status the PR list does, or was already fetched for it.
    private func has(_ status: PRStatus?) -> Bool {
        guard let status, let conversation else { return true }
        return status == conversation.status || status == answeredStatus
    }

    /// A poll reported a newer update, or a status that moved without `updatedAt`: CI, or a review GitHub hasn't dated yet.
    func isStale(comparedWith pr: RemotePR?) -> Bool {
        guard let conversation, let pr else { return false }
        return pr.updatedAt > conversation.updatedAt || !has(pr.status)
    }

    /// Runs what the page asked for when the viewer may; false when it wasn't allowed or GitHub refused.
    func perform(_ request: ConversationRequest) async -> Bool {
        guard let conversation, let mutations = request.mutations(for: conversation) else {
            actionError = "GitHub doesn't let you do that here."
            return false
        }
        return await perform(mutations)
    }

    /// Shows the change at once, runs it, then refetches; a refusal refetches too, which undoes the optimistic copy.
    func perform(_ mutations: [ConversationMutation]) async -> Bool {
        guard var updated = conversation else { return false }
        for mutation in mutations { updated = updated.applying(mutation) }
        conversation = updated
        actionError = nil
        let change = unconfirmed.begin(mutations, on: subject)
        for mutation in mutations {
            do {
                try await Self.run(mutation, dryRun: GitHubWrites.dryRun)
            } catch {
                unconfirmed.drop(change)
                actionError = "Couldn't \(mutation.verb): \(error.userMessage)"
                await reload()
                return false
            }
        }
        unconfirmed.landed(change, fetchesStarted: fetchesStarted)
        if !GitHubWrites.dryRun { await reload() }
        return true
    }

    @concurrent static func run(_ mutation: ConversationMutation, dryRun: Bool) async throws {
        if dryRun {
            GitHubWrites.printSkipped(mutation.arguments, stdin: mutation.input)
            return
        }
        let output = try await Shell.run(mutation.arguments, stdin: mutation.input)
        _ = try GraphQL.decode(MutationPayload.self, from: Data(output.utf8))
    }

    private struct MutationPayload: Decodable {}

    /// Debug snapshots: shows a conversation with parts the real one lacks, e.g. a review thread.
    func simulate(_ conversation: PRConversation) {
        self.conversation = conversation
    }

    /// Starts a visit: dots stay on what is newer than the previous visit until the next one.
    func beginVisit(_ ref: PullRequestRef) {
        seenBefore = PullRequestState.load(repo: ref.repo, number: ref.number).conversationSeenAt
        markSeen(ref)
    }

    func markSeen(_ ref: PullRequestRef) {
        var state = PullRequestState.load(repo: ref.repo, number: ref.number)
        state.conversationSeenAt = .now
        try? state.save(repo: ref.repo, number: ref.number)
    }

    func document(key: String) -> ConversationDocument {
        ConversationDocument(
            key: key, conversation: conversation, seenBefore: seenBefore, loading: isLoading && conversation == nil,
            error: conversation == nil ? errorMessage : nil)
    }
}
