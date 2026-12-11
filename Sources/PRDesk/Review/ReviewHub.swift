import Foundation
import Observation

/// Where a review stands between the user and Claude.
enum ReviewStatus: Equatable {
    case unreviewed     // no review sent yet
    case waiting        // review sent, branch unchanged since
    case newCommits     // Claude committed after the last review
}

/// The reviews the main window lists, which one is selected, and a model per review so switching keeps its state.
@MainActor
@Observable
final class ReviewHub {
    var selection: ReviewTarget?
    /// Latest known branch tip per review, for the status badges.
    private(set) var tips: [ReviewTarget: String] = [:]
    private(set) var liveSessions: [LiveSession] = []
    /// `reviewedHead` of GitHub drafts whose model hasn't loaded, read from ~/.prdesk/prs.
    private(set) var draftReviewedHeads: [ReviewTarget: String] = [:]

    @ObservationIgnored private var models: [ReviewTarget: ReviewModel] = [:]
    @ObservationIgnored private var isRefreshing = false
    @ObservationIgnored private let store: AppStore

    init(store: AppStore) {
        self.store = store
    }

    var localTargets: [ReviewTarget] { store.localTrials.map { .trial($0.id) } }
    var draftTargets: [ReviewTarget] { store.draftsToReview.map { .pullRequest(repo: $0.repo, number: $0.number) } }
    var targets: [ReviewTarget] { localTargets + draftTargets }

    var selectedModel: ReviewModel? { selection.map(model(for:)) }

    func model(for target: ReviewTarget) -> ReviewModel {
        if let model = models[target] { return model }
        let model = ReviewModel(
            target: target, tipWatcher: store.tipWatcher, replyStore: store.replyStore, runTracker: store.runTracker)
        models[target] = model
        return model
    }

    /// Routes a page event to the review it came from, which may no longer be the selected one.
    func handle(_ event: DiffWebEvent) {
        guard let key = event.key, let model = models.values.first(where: { $0.target.storageKey == key }) else { return }
        model.handle(event)
    }

    /// Call when trials or drafts change: drops models of reviews that are gone and picks up record edits.
    func reviewsChanged() {
        let current = Set(targets)
        models = models.filter { current.contains($0.key) }
        for model in models.values { model.refreshTrial(from: store.localTrials) }
        if let selection, !current.contains(selection) { self.selection = nil }
        if selection == nil { selection = targets.first }
    }

    /// Forgets a published or discarded review and selects its neighbour.
    func finished(_ target: ReviewTarget) {
        let list = targets
        if selection == target, let index = list.firstIndex(of: target) {
            let remaining = list.filter { $0 != target }
            selection = remaining.isEmpty ? nil : remaining[min(index, remaining.count - 1)]
        }
        models[target] = nil
        tips[target] = nil
    }

    func selectReview(offset: Int) {
        let list = targets
        guard !list.isEmpty else { return }
        guard let selection, let index = list.firstIndex(of: selection) else {
            self.selection = offset > 0 ? list.first : list.last
            return
        }
        self.selection = list[min(max(index + offset, 0), list.count - 1)]
    }

    func noteTip(_ tip: String?, for target: ReviewTarget) {
        if let tip, tips[target] != tip { tips[target] = tip }
    }

    func reviewedHead(for target: ReviewTarget) -> String? {
        if let head = models[target]?.context?.reviewedHead { return head }
        switch target {
        case .trial(let id): return store.localTrials.first { $0.id == id }?.reviewedHead
        case .pullRequest: return draftReviewedHeads[target]
        }
    }

    func status(for target: ReviewTarget) -> ReviewStatus {
        guard let reviewed = reviewedHead(for: target) else { return .unreviewed }
        guard let tip = tips[target] ?? models[target]?.diff?.tip else { return .waiting }
        return tip == reviewed ? .waiting : .newCommits
    }

    /// Notifies about replies Claude appended to a review's replies file.
    func repliesArrived(_ storageKey: String, _ replies: [ClaudeReply]) {
        guard let first = replies.first else { return }
        let body = String(first.body.prefix(200))
        if let trial = store.localTrials.first(where: { ReviewTarget.trial($0.id).storageKey == storageKey }) {
            Notifier.post(title: "Claude replied on \(trial.branch)", body: body, url: nil, kind: .claudeReplied)
        } else if let pr = store.remotePRs.first(where: {
            ReviewTarget.pullRequest(repo: $0.repo, number: $0.number).storageKey == storageKey
        }) {
            Notifier.post(title: "Claude replied on \(pr.headRef)", body: body, url: pr.url, kind: .claudeReplied)
        }
    }

    func liveSession(for context: ReviewContext) -> LiveSession? {
        LiveSessionRegistry.session(for: context, among: liveSessions)
    }

    /// Re-reads live sessions and the tips of reviews that have been reviewed, for the badges.
    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        liveSessions = LiveSessionRegistry.sessions()
        for pr in store.draftsToReview {
            let target = ReviewTarget.pullRequest(repo: pr.repo, number: pr.number)
            draftReviewedHeads[target] = PullRequestState.load(repo: pr.repo, number: pr.number).reviewedHead
        }
        for trial in store.localTrials where trial.reviewedHead != nil {
            noteTip(await DiffLoader.currentTip(of: ReviewContext.forTrial(trial)), for: .trial(trial.id))
        }
        for pr in store.draftsToReview {
            let target = ReviewTarget.pullRequest(repo: pr.repo, number: pr.number)
            guard reviewedHead(for: target) != nil else { continue }
            noteTip(await Self.pullRequestTip(pr), for: target)
        }
    }

    /// Off the main actor: locating the clone may scan ~/Dev.
    @concurrent private nonisolated static func pullRequestTip(_ pr: RemotePR) async -> String? {
        await DiffLoader.pullRequestTip(repo: pr.repo, number: pr.number, headRef: pr.headRef, clone: RepoLocator.clone(of: pr.repo))
    }
}
