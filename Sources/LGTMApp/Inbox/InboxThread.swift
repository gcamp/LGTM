import Foundation
import Observation

/// What LGTM can render for a thread: a PR's or an issue's conversation, or only a summary of the notification.
enum InboxSubject: Hashable, Sendable {
    case pullRequest(PullRequestRef)
    case issue(PullRequestRef)
    case summary

    init(_ item: InboxItem) {
        guard let number = item.number else {
            self = .summary
            return
        }
        let ref = PullRequestRef(repo: item.repo, number: number)
        switch item.kind {
        case .pullRequest: self = .pullRequest(ref)
        case .issue: self = .issue(ref)
        default: self = .summary
        }
    }

    var ref: PullRequestRef? {
        switch self {
        case .pullRequest(let ref), .issue(let ref): ref
        case .summary: nil
        }
    }

    /// A PR is reviewed like one of the user's own: its diff, line comments and Send to Claude.
    var reviewTarget: ReviewTarget? {
        if case .pullRequest(let ref) = self { return .pullRequest(ref) }
        return nil
    }

    var conversation: ConversationSubject? {
        switch self {
        case .pullRequest(let ref): .pullRequest(ref)
        case .issue(let ref): .issue(ref)
        case .summary: nil
        }
    }

    /// The page's key, so a PR and an issue never share view state.
    var key: String? {
        switch self {
        case .pullRequest(let ref): "inbox:pr:\(ref.repo)#\(ref.number)"
        case .issue(let ref): "\(Self.issuePrefix)\(ref.repo)#\(ref.number)"
        case .summary: nil
        }
    }

    private static let issuePrefix = "inbox:issue:"

    /// The issue an issue's `key` names, e.g. the review key of a phone action on it.
    static func issue(key: String) -> PullRequestRef? {
        guard key.hasPrefix(issuePrefix), let hash = key.lastIndex(of: "#"),
              let number = Int(key[key.index(after: hash)...]) else { return nil }
        let repo = String(key[key.index(key.startIndex, offsetBy: issuePrefix.count)..<hash])
        return repo.contains("/") ? PullRequestRef(repo: repo, number: number) : nil
    }
}

/// The conversations of opened inbox threads, fetched on open and again once the thread moves past them.
@MainActor
@Observable
final class InboxThreadModel {
    private(set) var models: [String: ConversationModel] = [:]
    @ObservationIgnored private var reviewers: [String: ReviewersModel] = [:]
    /// Threads the user unsubscribed from here, until they subscribe again.
    private(set) var unsubscribed: Set<InboxItem.ID> = []
    /// Threads waiting to be fetched ahead, nearest the selection first.
    @ObservationIgnored private var prefetchQueue: [InboxItem] = []
    /// The `detailsKey` of every thread fetched ahead, so a thread is fetched again only once it moves.
    @ObservationIgnored private var prefetched: Set<String> = []
    @ObservationIgnored private var prefetching = 0
    /// A PR's conversation is its review model's, so prefetching here fills the review the thread opens in.
    @ObservationIgnored var pullRequestConversation: ((PullRequestRef) -> ConversationModel)?

    nonisolated static let prefetchLimit = 30
    static let prefetchConcurrency = 3

    /// Fetches the conversations nearest the selection ahead of time, so opening a thread never waits on GitHub, and
    /// forgets those of threads that left the inbox.
    func prefetch(_ list: [InboxItem], around selected: InboxItem.ID?) {
        let keys = Set(list.compactMap { InboxSubject($0).key })
        if models.keys.contains(where: { !keys.contains($0) }) { models = models.filter { keys.contains($0.key) } }
        reviewers = reviewers.filter { keys.contains($0.key) }
        let current = Set(list.compactMap(\.detailsKey))
        prefetched.formIntersection(current)
        prefetchQueue = Self.prefetchOrder(list, around: selected).filter { item in
            guard let key = item.detailsKey, !prefetched.contains(key) else { return false }
            return model(for: InboxSubject(item))?.isCurrent(asOf: item.updatedAt) != true
        }
        pumpPrefetch()
    }

    /// The PRs and issues to fetch ahead: the selected one, then those below it two for each one above.
    nonisolated static func prefetchOrder(_ list: [InboxItem], around selected: InboxItem.ID?) -> [InboxItem] {
        let start = selected.flatMap { id in list.firstIndex { $0.id == id } } ?? 0
        return list.indices
            .filter { InboxSubject(list[$0]) != .summary }
            .sorted { prefetchDistance($0, from: start) < prefetchDistance($1, from: start) }
            .prefix(prefetchLimit)
            .map { list[$0] }
    }

    /// ⇧⌘D works down the list, so threads below the selection count as nearer than those above.
    nonisolated private static func prefetchDistance(_ index: Int, from start: Int) -> Double {
        index >= start ? Double(index - start) : Double(start - index) * 2 - 0.5
    }

    private func pumpPrefetch() {
        while prefetching < Self.prefetchConcurrency, !prefetchQueue.isEmpty {
            let item = prefetchQueue.removeFirst()
            guard let key = item.detailsKey, prefetched.insert(key).inserted else { continue }
            prefetching += 1
            Task {
                await GitHubWork.$purpose.withValue(.prefetch) { await loadIfStale(item) }
                prefetching -= 1
                pumpPrefetch()
            }
        }
    }

    /// The thread's conversation model once it started loading.
    func model(for subject: InboxSubject) -> ConversationModel? {
        subject.key.flatMap { models[$0] }
    }

    /// The model a page event names.
    func model(key: String) -> ConversationModel? {
        models[key]
    }

    /// Made when the thread first loads, never while a view reads the models.
    private func makeModel(for subject: InboxSubject) -> ConversationModel? {
        guard let key = subject.key else { return nil }
        if let model = models[key] { return model }
        let shared: ConversationModel? = if case .pullRequest(let ref) = subject { pullRequestConversation?(ref) } else { nil }
        let model = shared ?? ConversationModel()
        models[key] = model
        return model
    }

    func reviewers(for subject: InboxSubject) -> ReviewersModel {
        let key = subject.key ?? ""
        if let model = reviewers[key] { return model }
        let model = ReviewersModel()
        if let ref = subject.ref { model.prepare(repo: ref.repo) }
        reviewers[key] = model
        return model
    }

    func conversation(for subject: InboxSubject) -> PRConversation? {
        subject.key.flatMap { models[$0]?.conversation }
    }

    func isLoading(_ subject: InboxSubject) -> Bool {
        subject.key.flatMap { models[$0]?.isLoading } ?? false
    }

    func error(for subject: InboxSubject) -> String? {
        subject.key.flatMap { key in models[key].flatMap { $0.conversation == nil ? $0.errorMessage : nil } }
    }

    /// Fetches unless the cached copy is at least as new as the notification.
    func loadIfStale(_ item: InboxItem) async {
        let subject = InboxSubject(item)
        guard let conversation = subject.conversation else { return }
        await makeModel(for: subject)?.loadIfStale(conversation, updatedAt: item.updatedAt)
    }

    func load(_ subject: InboxSubject) async {
        guard let conversation = subject.conversation else { return }
        await makeModel(for: subject)?.load(conversation)
    }

    /// The timeline for the page; the pane covers it with its own loading and error states.
    func timeline(for subject: InboxSubject) -> ConversationDocument? {
        guard let key = subject.key, let conversation = models[key]?.conversation else { return nil }
        return ConversationDocument(key: key, conversation: conversation, seenBefore: nil, loading: false, error: nil)
    }

    /// Mutes the thread on GitHub until someone mentions the user, or subscribes them again.
    func setSubscribed(_ subscribed: Bool, _ item: InboxItem, inbox: InboxPoller) async {
        if subscribed { unsubscribed.remove(item.id) } else { unsubscribed.insert(item.id) }
        if await !inbox.setSubscribed(subscribed, item) {
            if subscribed { unsubscribed.insert(item.id) } else { unsubscribed.remove(item.id) }
        }
    }
}

/// The page header of a thread's conversation: the PR's or issue's title, state and description, with why it's here.
enum InboxThreadHeader {
    /// `showsAge` off leaves out "updated 5 minutes ago", which would change the phone's copy every minute.
    static func make(_ item: InboxItem, conversation: PRConversation, key: String, showsAge: Bool = true) -> DiffHeader {
        DiffHeader(
            key: key, title: conversation.title.isEmpty ? item.title : conversation.title, body: conversation.body,
            meta: meta(item, conversation: conversation, showsAge: showsAge), number: item.number.map { "#\($0)" },
            numberURL: item.url.absoluteString, state: state(of: conversation),
            editable: conversation.can.update)
    }

    /// The pill: an issue closed as done reads as completed, one closed otherwise as not planned.
    static func state(of conversation: PRConversation) -> String {
        switch conversation.state {
        case "MERGED": return "merged"
        case "CLOSED" where conversation.isIssue: return conversation.stateReason == "NOT_PLANNED" ? "not-planned" : "completed"
        case "CLOSED": return "closed"
        default: return conversation.isDraft ? "draft" : "open"
        }
    }

    static func meta(_ item: InboxItem, conversation: PRConversation, showsAge: Bool = true) -> [DiffHeader.Item] {
        var items: [DiffHeader.Item] = [.init(text: item.repo, url: "https://github.com/\(item.repo)")]
        if let head = conversation.headRef, let base = conversation.baseRef {
            items.append(.init(text: "\(head) → \(base)", copy: head))
        }
        if let author = conversation.author {
            items.append(.init(text: author.login, avatar: author.avatarURL))
        }
        items.append(.init(text: item.reasonLabel))
        if showsAge { items.append(.init(text: "updated \(item.updatedAt.formatted(.relative(presentation: .named)))", minor: true)) }
        return items
    }
}
