import Foundation
import Observation

/// State behind one review: the resolved target, its diff, and the in-progress review. Kept per target across switches.
@MainActor
@Observable
final class ReviewModel {
    let target: ReviewTarget
    private(set) var context: ReviewContext?
    private(set) var diff: LoadedDiff?
    private(set) var diffVersion = 0
    private(set) var draft: ReviewDraft
    private(set) var isLoading = false
    private(set) var isBusy = false
    var mode: DiffMode = .full
    var errorMessage: String?
    var statusMessage: String?
    /// Set when a review fell back to the clipboard because its session isn't running.
    private(set) var offersClaudeApp = false
    /// The diff's files and the comments it no longer contains, as the page reports them.
    private(set) var files: [DiffFile] = []
    private(set) var outdatedCommentIDs: Set<String> = []
    private(set) var currentFileIndex: Int?
    /// Scroll position and collapsed files the page saved when the user switched to another review.
    @ObservationIgnored private(set) var pageState: String?

    /// Global so a recreated model never reuses a version the page already rendered for its key.
    private static var nextDiffVersion = 0

    private let tipWatcher: BranchTipWatcher?

    init(target: ReviewTarget, tipWatcher: BranchTipWatcher? = nil) {
        self.target = target
        self.tipWatcher = tipWatcher
        self.draft = ReviewDraft.load(for: target)
    }

    var comments: [ReviewComment] { draft.comments }

    var canToggleSinceLastReview: Bool { diff?.canShowSinceLastReview == true || mode == .sinceLastReview }

    func load() async {
        isLoading = true
        defer { isLoading = false }
        do {
            let context = try await ReviewContext.resolve(target)
            self.context = context
            let diff = try await DiffLoader.load(context, mode: mode)
            self.diff = diff
            mode = diff.mode
            bumpDiffVersion()
            errorMessage = nil
        } catch {
            errorMessage = String(describing: error)
        }
    }

    /// Loads on first selection; afterwards only reloads when the branch moved.
    func loadOrRefresh() async {
        if diff == nil {
            guard !isLoading else { return }
            await load()
        } else {
            await reloadIfTipMoved()
        }
    }

    var document: DiffDocument? {
        diff.map { DiffDocument(key: target.storageKey, version: diffVersion, patch: $0.patch, comments: comments, viewState: pageState) }
    }

    func handle(_ event: DiffWebEvent) {
        switch event.type {
        case "comments":
            if let comments = event.comments { updateComments(comments) }
        case "outline":
            files = event.files ?? []
            outdatedCommentIDs = Set(event.outdated ?? [])
        case "currentFile":
            currentFileIndex = event.index.flatMap { $0 >= 0 ? $0 : nil }
        case "viewState":
            pageState = event.state
        case "saveHeader":
            if let title = event.title, let body = event.body { saveTitleAndBody(title: title, body: body) }
        default:
            break
        }
    }

    func setMode(_ newMode: DiffMode) async {
        guard newMode != mode else { return }
        mode = newMode
        await load()
    }

    /// Called when the watcher sees the branch move after a sent review.
    func tipMoved(to tip: String?) async {
        guard let tip, let shown = diff?.tip, tip != shown, !isLoading else { return }
        await showNewCommits()
    }

    /// Called when the window becomes key: Claude may have committed while the user was elsewhere.
    func reloadIfTipMoved() async {
        guard let context, let shown = diff?.tip, !isLoading, !isBusy else { return }
        guard let tip = await DiffLoader.currentTip(of: context), tip != shown else { return }
        await showNewCommits()
    }

    private func showNewCommits() async {
        if context?.reviewedHead != nil { mode = .sinceLastReview }
        await load()
        if diff?.mode == .sinceLastReview { statusMessage = "New commits since your last review" }
    }

    /// Picks up title/body edits Claude made to the registry record without reloading the diff.
    func refreshTrial(from trials: [LocalTrial]) {
        guard case .trial(let id) = target, let trial = trials.first(where: { $0.id == id }), context?.trial != trial else { return }
        context = ReviewContext.forTrial(trial)
    }

    func updateComments(_ comments: [ReviewComment]) {
        draft.comments = comments
        persistDraft()
    }

    func updateOverallComment(_ text: String) {
        draft.overallComment = text
        persistDraft()
    }

    func formattedReview() -> String? {
        context.map { ReviewFormatter.message(for: $0, overall: draft.overallComment, comments: draft.comments) }
    }

    /// Delivers the review, then records the reviewed head and clears the sent comments.
    func sendReview() async -> Bool {
        guard let context, let message = formattedReview() else { return false }
        guard !draft.comments.isEmpty || !draft.overallComment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            errorMessage = ReviewError.nothingToSend.localizedDescription
            return false
        }
        isBusy = true
        defer { isBusy = false }
        do {
            let result = try await ReviewDeliveries.current.deliver(message, to: context)
            if let tip = diff?.tip { try recordReviewedHead(tip, context: context) }
            draft = ReviewDraft(lastSentMessage: message, lastSentAt: .now)
            persistDraft()
            bumpDiffVersion()
            statusMessage = result.statusText
            if case .copiedToClipboard = result { offersClaudeApp = ClaudeAppLauncher.canReopen(context) }
            if let tip = diff?.tip { tipWatcher?.reviewSent(context, tip: tip) }
            return true
        } catch {
            errorMessage = String(describing: error)
            return false
        }
    }

    /// Reopens the review's session in the Claude app and delivers the last sent review to it.
    func openInClaudeApp() async {
        guard let context, let message = draft.lastSentMessage else { return }
        isBusy = true
        defer { isBusy = false }
        statusMessage = "Opening the session in the Claude app…"
        do {
            let result = try await ClaudeAppLauncher.openAndDeliver(message, to: context)
            statusMessage = result.statusText
            if case .sentToSession = result { offersClaudeApp = false }
        } catch {
            statusMessage = nil
            errorMessage = String(describing: error)
        }
    }

    func saveTitleAndBody(title: String, body: String) {
        guard var context else { return }
        do {
            if var trial = context.trial {
                trial.title = title
                trial.body = body
                try TrialStore.save(trial)
                context = ReviewContext.forTrial(trial)
            } else if let pullRequest = context.pullRequest {
                var state = PullRequestState.load(repo: pullRequest.repo, number: pullRequest.number)
                state.title = title
                state.body = body
                try state.save(repo: pullRequest.repo, number: pullRequest.number)
                context.title = title
                context.body = body
            }
            self.context = context
        } catch {
            errorMessage = String(describing: error)
        }
    }

    func publish() async -> URL? {
        guard let context else { return nil }
        isBusy = true
        defer { isBusy = false }
        do {
            return try await Publishing.publish(context)
        } catch {
            errorMessage = String(describing: error)
            return nil
        }
    }

    func discard(_ options: Publishing.DiscardOptions) async -> Bool {
        guard let context else { return false }
        isBusy = true
        defer { isBusy = false }
        do {
            try await Publishing.discard(context, options: options)
            return true
        } catch {
            errorMessage = String(describing: error)
            return false
        }
    }

    private func recordReviewedHead(_ tip: String, context: ReviewContext) throws {
        if case .trial(let id) = target, var trial = TrialStore.record(id) {
            trial.reviewedHead = tip
            try TrialStore.save(trial)
            self.context = ReviewContext.forTrial(trial)
        } else if let pullRequest = context.pullRequest {
            var state = PullRequestState.load(repo: pullRequest.repo, number: pullRequest.number)
            state.reviewedHead = tip
            try state.save(repo: pullRequest.repo, number: pullRequest.number)
            self.context?.reviewedHead = tip
        }
    }

    private func bumpDiffVersion() {
        Self.nextDiffVersion += 1
        diffVersion = Self.nextDiffVersion
    }

    private func persistDraft() {
        do {
            try draft.save(for: target)
        } catch {
            errorMessage = String(describing: error)
        }
    }
}
