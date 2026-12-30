import Foundation

/// Publishes what the phone reads: the index of the sidebar and inbox, and a document per review, uploading only what changed.
@MainActor
final class RemotePublisher {
    /// A diff bigger than this goes without its patch; the phone still shows the conversation.
    static let maxPatchBytes = 5_000_000

    private let projects: ProjectStore
    private let store: AppStore
    private let hub: ReviewHub
    private let quickActions: QuickActionRunner
    private let issues: IssueConversations
    /// The hash of each document on the relay, by id; nil until read back from the relay after launch or pairing.
    private var uploaded: [String: String]?
    /// What the phone got, kept across launches in place of the diffs.
    private var sent = Sent()
    private var saved: Sent?
    private let cacheFile: String
    /// Reviews whose conversation this launch already restored, or tried to.
    private var restored: Set<ReviewTarget> = []
    /// Reviews can take minutes to render, and the phone's filters go by the index, so it goes out again meanwhile.
    private static let indexInterval: TimeInterval = 30
    private var indexedAt = Date.distantPast

    struct Sent: Codable, Equatable {
        /// The build that rendered it; another may render the same review differently.
        var build: Date?
        /// Each review's and issue's document, by key.
        var documents: [String: DocumentRef] = [:]
        var reviews: [ReviewTarget: Rendered] = [:]
    }

    /// A review as last uploaded: enough to skip it, and to fill its index row.
    struct Rendered: Codable, Equatable {
        /// Nil when it must be rendered again: it came from a model the user had open, or from another build.
        var inputs: RenderInputs?
        var document: DocumentRef
        var head: String?
        var can: RemoteIndex.Abilities
        /// The repo whose people can be asked to review it.
        var reviewerRepo: String?
    }

    /// What a review's document depends on that can be read without loading it.
    struct RenderInputs: Codable, Equatable {
        var head: String?
        var updatedAt: Date?
        var status: PRStatus?
        var trial: LocalTrial?
        /// The commit of a PR last reviewed, which the diff since then starts at; a trial's is in `trial`.
        var reviewedHead: String?
        var replies: [ClaudeReply]
        var draft: ReviewDraft
        var snooze: SnoozeRecord?
        var project: String?
        var hidingWhitespace: Bool
        /// Reviewers picked for a trial or draft, and those GitHub lists: changing them moves nothing else here.
        var heldReviewers: [String]
        var reviewers: [ReviewerVerdict]?
        var stack: StackDocument?
    }

    init(
        store: AppStore, projects: ProjectStore, hub: ReviewHub, quickActions: QuickActionRunner, issues: IssueConversations,
        cacheFile: String = LaunchCache.published
    ) {
        self.projects = projects
        self.store = store
        self.hub = hub
        self.quickActions = quickActions
        self.issues = issues
        self.cacheFile = cacheFile
    }

    /// Has the next publish compare with the relay afresh, after pairing again or an error; what it still holds stays.
    func reset() {
        uploaded = nil
    }

    /// Loads what changed since the last publish, then uploads changed documents, drops gone ones and writes the index. After a
    /// launch the index also goes first, with the documents the relay already has.
    func publish(to channel: SyncChannel) async throws {
        var uploaded: [String: String]
        if let known = self.uploaded {
            uploaded = known
        } else {
            uploaded = Dictionary(try await channel.client.documents().map { ($0.id, $0.hash) }, uniquingKeysWith: { first, _ in first })
            loadSent()
            // With nothing kept, the list on the relay is better than one whose rows can't be opened: it stays until the end.
            indexedAt = sent.reviews.isEmpty && uploaded[DocumentID.index] != nil ? .distantFuture : .distantPast
        }
        try await publishIndexIfDue(to: channel, uploaded: &uploaded)
        var published: [String: DocumentRef] = [:]
        let targets = targetsToPublish()
        for target in targets {
            guard let document = try await publishReview(target, to: channel, uploaded: &uploaded) else { continue }
            published[target.storageKey] = document
            sent.documents[target.storageKey] = document
            try await publishIndexIfDue(to: channel, uploaded: &uploaded)
        }
        let publishing = Set(targets)
        sent.reviews = sent.reviews.filter { publishing.contains($0.key) }
        let people = try await publishPeople(to: channel, uploaded: &uploaded)
        var issueRefs: Set<PullRequestRef> = []
        for item in issueDocumentThreads() {
            guard case .issue(let ref) = InboxSubject(item), let key = InboxSubject(item).key else { continue }
            issueRefs.insert(ref)
            guard let document = try await publishIssue(item, ref: ref, key: key, to: channel, uploaded: &uploaded) else { continue }
            published[key] = document
        }
        issues.keep(issueRefs)
        let kept = Set(published.values.map(\.id)).union(people).union([DocumentID.index])
        for id in uploaded.keys where !kept.contains(id) {
            try await channel.client.deleteDocument(id)
            uploaded[id] = nil
        }
        try await publishIndex(documents: published, to: channel, uploaded: &uploaded)
        self.uploaded = uploaded
        sent.documents = published
        await saveSent()
    }

    /// The index amid a publish, with the last documents the relay has. Saves the progress, for a launch that interrupts it.
    private func publishIndexIfDue(to channel: SyncChannel, uploaded: inout [String: String]) async throws {
        guard -indexedAt.timeIntervalSinceNow >= Self.indexInterval else { return }
        let known = sent.documents.filter { uploaded[$0.value.id] == $0.value.hash }
        try await publishIndex(documents: known, to: channel, uploaded: &uploaded)
        await saveSent()
    }

    private func publishIndex(documents: [String: DocumentRef], to channel: SyncChannel, uploaded: inout [String: String]) async throws {
        _ = try await upload(index(documents: documents), as: DocumentID.index, to: channel, uploaded: &uploaded)
        indexedAt = .now
    }

    private func loadSent() {
        guard saved == nil else { return }
        sent = LaunchCache.load(Sent.self, from: cacheFile) ?? Sent()
        saved = sent
        if sent.build != LaunchCache.build {
            for target in sent.reviews.keys { sent.reviews[target]?.inputs = nil }
            sent.build = LaunchCache.build
        }
    }

    private func saveSent() async {
        guard saved != sent else { return }
        saved = sent
        let (sent, file) = (sent, cacheFile)
        await Task.detached { LaunchCache.save(sent, as: file) }.value
    }

    // MARK: - Which reviews

    /// The inbox's PRs, unread first, then unsnoozed rows: unread, Needs Me Now, PRs, trials by priority, archived. Capped.
    func targetsToPublish() -> [ReviewTarget] {
        let sidebar = store.allProjects
        let folding = phoneInbox(sidebar)
        let replies = hub.unreadReplyInbox(folding.unfolded)
        let unreadThreads = folding.unfolded.filter { $0.unread || replies.contains($0.id) }
        let inbox = (unreadThreads + folding.unfolded).compactMap { InboxSubject($0).reviewTarget }

        let archived = Set(sidebar.groups.filter(\.project.archived).flatMap(\.items).map(\.target))
        let rows = sidebar.items.filter { !store.isSnoozed($0.target) }
        let notified = folding.unreadRows
        let unread = rows.filter { notified.contains($0.target) || hub.hasUnreadReplies($0.target) }
        let current = rows.filter { !archived.contains($0.target) }
        let statuses = hub.sidebarStatuses(sidebar, quickActions: quickActions)
        let needsMeNow = current.filter { !SidebarStatus.needsMeNow.isDisjoint(with: statuses[$0.target] ?? []) }
        // Publishing drops a trial's priority, so its PR would otherwise fall behind every trial.
        let pullRequests = current.filter { if case .pullRequest = $0 { true } else { false } }
        let ordered = [unread, needsMeNow, pullRequests, current, rows].flatMap(Self.byPriority).map(\.target)
        var seen: Set<ReviewTarget> = []
        return Array((inbox + ordered).filter { seen.insert($0).inserted }.prefix(PhonePreferences.publishedReviewLimit))
    }

    /// Most urgent first, in the sidebar's order within a priority; PRs have none and go last.
    private static func byPriority(_ items: [ProjectItem]) -> [ProjectItem] {
        (0...TrialPriority.allCases.count).flatMap { rank in items.filter { $0.priorityRank == rank } }
    }

    /// The inbox as the phone first shows it: threads of archived projects' rows stay in it.
    private func phoneInbox(_ sidebar: SidebarGrouping) -> InboxFolding {
        var current = sidebar
        current.groups.removeAll { $0.project.archived }
        return InboxFolding(inbox: store.inbox, sidebar: current)
    }

    // MARK: - Review documents

    /// Uploads the review if it changed. One the Mac hasn't loaded goes through a throwaway model, so the Mac holds no
    /// more diffs than the user opened but keeps the conversation it fetched, and is skipped while nothing it depends on moved.
    private func publishReview(
        _ target: ReviewTarget, to channel: SyncChannel, uploaded: inout [String: String]
    ) async throws -> DocumentRef? {
        let model: ReviewModel
        var inputs: RenderInputs?
        if let loaded = hub.loadedModel(for: target) {
            model = loaded
        } else {
            await restoreConversations(for: target)
            let current = await renderInputs(for: target)
            if let previous = sent.reviews[target], previous.inputs == current, uploaded[previous.document.id] == previous.document.hash {
                return previous.document
            }
            model = ReviewModel(
                target: target, replyStore: store.replyStore, conversation: hub.model(for: target).conversation)
            inputs = current
        }
        await GitHubWork.$purpose.withValue(.prefetch) { await refresh(model) }
        guard var review = await reviewDocument(model) else { return nil }
        review.reviewers = await reviewers(of: model)
        review.thread = model.deliveryThreadId.flatMap { T3Threads.thread($0) }
        let document = try await upload(review, to: channel, uploaded: &uploaded)
        // As they are now that the conversation loaded, so the next publish compares with what was sent.
        inputs?.heldReviewers = ReviewersModel.savedPicks(for: target)
        inputs?.reviewers = model.conversation.conversation?.reviewers
        sent.reviews[target] = Rendered(
            inputs: inputs, document: document, head: review.headSha, can: reviewAbilities(of: model), reviewerRepo: review.reviewers?.repo)
        return document
    }

    /// Once per launch, reads back the conversations `renderInputs` looks at: the review's, and the one at the bottom of its stack.
    private func restoreConversations(for target: ReviewTarget) async {
        for target in [store.stacks.chain(of: target).first?.target, target].compactMap(\.self)
        where sent.reviews[target] != nil && restored.insert(target).inserted {
            let conversation = hub.model(for: target).conversation
            let listed = store.listedPR(target)
            let ref = switch target {
            case .pullRequest(let ref): ref as PullRequestRef?
            case .trial: store.trial(target)?.draftPullRequest
            }
            guard conversation.conversation == nil, let ref else { continue }
            await GitHubWork.$purpose.withValue(.prefetch) {
                await conversation.loadIfStale(
                    ref, updatedAt: listed?.updatedAt ?? inboxItem(for: target)?.updatedAt, status: listed?.status)
            }
        }
    }

    /// The review's reviewers and who to suggest. The hub's model keeps them, as `model` may be a throwaway. GitHub is
    /// only asked about the user's own reviews that nobody was asked to look at; on others the phone searches.
    private func reviewers(of model: ReviewModel) async -> RemoteReviewers? {
        guard let context = model.context else { return nil }
        let reviewers = hub.model(for: model.target).reviewers
        let conversation = model.conversation.conversation
        reviewers.prepare(context)
        guard let published = reviewers.published(context, conversation: conversation) else { return nil }
        guard published.hasNobody(changes: []), conversation?.viewerDidAuthor ?? true else { return published }
        await GitHubWork.$purpose.withValue(.prefetch) {
            await reviewers.prefetchSuggestions(ref: model.pullRequestRef, files: model.files, head: model.diff?.tip)
        }
        return reviewers.published(context, conversation: conversation)
    }

    /// Uploads the people of each repo the phone can pick reviewers in; returns their documents' ids.
    private func publishPeople(to channel: SyncChannel, uploaded: inout [String: String]) async throws -> Set<String> {
        var ids: Set<String> = []
        for repo in Set(sent.reviews.values.compactMap { $0.reviewerRepo?.lowercased() }).sorted() {
            let people = await GitHubWork.$surface.withValue(.reviewers) {
                await GitHubWork.$purpose.withValue(.prefetch) { await ReviewerDirectory.shared.people(in: repo) }
            }
            let id = DocumentID.people(repo)
            // Kept when GitHub can't say: the phone's last list still works.
            ids.insert(id)
            if let people { _ = try await upload(people, as: id, to: channel, uploaded: &uploaded) }
        }
        return ids
    }

    private func upload(_ review: RemoteReview, to channel: SyncChannel, uploaded: inout [String: String]) async throws -> DocumentRef {
        try await upload(review, as: DocumentID.review(review.key), to: channel, uploaded: &uploaded)
    }

    private func upload(
        _ value: some Encodable, as id: String, to channel: SyncChannel, uploaded: inout [String: String]
    ) async throws -> DocumentRef {
        let (plaintext, hash) = try channel.encode(value)
        if uploaded[id] != hash {
            try await channel.putDocument(id, plaintext: plaintext, hash: hash)
            uploaded[id] = hash
        }
        return DocumentRef(id: id, hash: hash)
    }

    /// An inbox issue: its conversation with no diff, fetched again only once the notification is newer than the copy.
    private func publishIssue(
        _ item: InboxItem, ref: PullRequestRef, key: String, to channel: SyncChannel, uploaded: inout [String: String]
    ) async throws -> DocumentRef? {
        let model = issues.model(for: ref)
        await GitHubWork.$purpose.withValue(.prefetch) { await model.loadIfStale(.issue(ref), updatedAt: item.updatedAt) }
        guard let review = Self.issueDocument(item, model: model, key: key) else { return nil }
        return try await upload(review, to: channel, uploaded: &uploaded)
    }

    /// What the Mac's inbox page gets for the issue: a diffless document, its header and its timeline.
    static func issueDocument(_ item: InboxItem, model: ConversationModel, key: String) -> RemoteReview? {
        guard let conversation = model.conversation else { return nil }
        let diff = DiffDocument(
            key: key, version: 0, patch: nil, comments: [], threads: DiffThreads(key: key, comments: [], threads: [:], overall: []),
            viewState: nil, diffless: true)
        let header = InboxThreadHeader.make(item, conversation: conversation, key: key, showsAge: false)
        let timelineEncoder = JSONEncoder()
        timelineEncoder.dateEncodingStrategy = .millisecondsSince1970
        return RemoteReview(
            key: key, headSha: nil, diff: try? JSONValue(encoding: diff), header: try? JSONValue(encoding: header),
            timeline: try? JSONValue(encoding: model.document(key: key), encoder: timelineEncoder))
    }

    private func renderInputs(for target: ReviewTarget) async -> RenderInputs {
        let listed = store.listedPR(target)
        var head = listed?.headOid
        var trial: LocalTrial?
        if let found = store.trial(target) {
            trial = found
            head = await DiffLoader.currentTip(of: ReviewContext.forTrial(found))
        }
        var reviewedHead: String?
        if case .pullRequest(let ref) = target {
            reviewedHead = PullRequestState.load(repo: ref.repo, number: ref.number).reviewedHead
        }
        return RenderInputs(
            head: head, updatedAt: listed?.updatedAt ?? inboxItem(for: target)?.updatedAt, status: listed?.status, trial: trial,
            reviewedHead: reviewedHead, replies: store.replyStore.replies(for: target), draft: ReviewDraft.load(for: target),
            snooze: store.snooze(for: target),
            project: store.project(for: target)?.id, hidingWhitespace: hidingWhitespace,
            heldReviewers: ReviewersModel.savedPicks(for: target),
            reviewers: hub.model(for: target).conversation.conversation?.reviewers, stack: hub.stackDocument(of: target))
    }

    private var hidingWhitespace: Bool {
        UserDefaults.standard.object(forKey: Preferences.hidesWhitespaceKey) as? Bool ?? Preferences.defaultHidesWhitespace
    }

    /// What the page would get for the review, from a model brought up to date.
    private func reviewDocument(_ model: ReviewModel) async -> RemoteReview? {
        await Self.document(
            model: model, header: ReviewHeader(model: model, store: store, hub: hub, inboxItem: inboxItem(for: model.target)).header,
            hidingWhitespace: hidingWhitespace)
    }

    private func refresh(_ model: ReviewModel) async {
        let listed = store.listedPR(model.target)
        if model.diff == nil {
            if !model.isLoading, model.errorMessage == nil { await model.load() }
        } else if let listed {
            if let head = listed.headOid, head != model.diff?.tip, !model.isLoading { await model.load() }
        } else {
            await model.reloadIfTipMoved()
        }
        guard let ref = model.pullRequestRef else { return }
        await model.conversation.loadIfStale(
            ref, updatedAt: listed?.updatedAt ?? inboxItem(for: model.target)?.updatedAt, status: listed?.status)
    }

    private func inboxItem(for target: ReviewTarget) -> InboxItem? {
        guard store.sidebarItem(target) == nil else { return nil }
        return store.inbox.first { InboxSubject($0).reviewTarget == target }
    }

    /// The part of a `DiffDocument` that depends on which commits it spans.
    private struct DiffChanges: Encodable {
        var patch: String
        var generated: [String: Bool]
        var cut: [OversizedFiles.CutFile]
    }

    /// What `DiffWebView` hands the page for the review, as JSON, with the diff both whole and since the last review; nil when
    /// nothing has loaded.
    static func document(model: ReviewModel, header: DiffHeader?, hidingWhitespace: Bool) async -> RemoteReview? {
        let key = model.target.storageKey
        let diffs = await model.diffsForPhone()
        var diff = diffs == nil ? model.document(for: .conversation, hidingWhitespace: hidingWhitespace)
            : model.document(of: diffs?.full, hidingWhitespace: hidingWhitespace)
        diff?.viewState = nil
        if (diff?.patch?.utf8.count ?? 0) > maxPatchBytes { diff?.patch = nil }
        let since = diffs?.sinceLastReview.flatMap { page -> DiffChanges? in
            let patch = page.patch(hidingWhitespace: hidingWhitespace)
            return patch.utf8.count > maxPatchBytes ? nil
                : DiffChanges(patch: patch, generated: page.diff.generated, cut: page.diff.cut)
        }
        let timeline = model.pullRequestRef == nil ? nil : model.conversation.document(key: key)
        guard diff != nil || timeline?.conversation != nil else { return nil }
        let timelineEncoder = JSONEncoder()
        timelineEncoder.dateEncodingStrategy = .millisecondsSince1970
        var review = RemoteReview(
            key: key, headSha: diffs?.tip, diff: diff.flatMap { try? JSONValue(encoding: $0) },
            header: header.flatMap { try? JSONValue(encoding: $0) },
            timeline: timeline.flatMap { try? JSONValue(encoding: $0, encoder: timelineEncoder) },
            diffOmitted: diffs != nil && diff?.patch == nil)
        review.sinceLastReview = since.flatMap { try? JSONValue(encoding: $0) }
        return review
    }

    // MARK: - Index

    /// Limit expensive issue conversation downloads independently of the full inbox listing.
    nonisolated static let issueDocumentLimit = 30
    /// Maximum unread threads considered for issue downloads.
    nonisolated static let unreadIssueDocumentLimit = 100

    /// What each row shows the sidebar's filter and tail, worked out once per index.
    private struct RowState {
        var statuses: [ReviewTarget: Set<SidebarStatus>]
        var notifications: [ReviewTarget: [InboxItem]]
        var needsUser: Set<ReviewTarget>
        var notified: Set<ReviewTarget>
        var attention: Set<ReviewTarget>
        var snoozedOnGroup: Set<ReviewTarget>
    }

    func index(documents: [String: DocumentRef], now: Date = .now) -> RemoteIndex {
        // Publish both archive views without changing the Mac window's settings.
        let sidebar = store.allProjects
        let folding = InboxFolding(inbox: store.inbox, sidebar: sidebar)
        let threads = phoneInbox(sidebar).unfolded
        let alwaysInInbox = Set(folding.unfolded.map(\.id))
        let notified = folding.unreadRows
        let statuses = hub.sidebarStatuses(sidebar, quickActions: quickActions, snoozed: store.snoozedTargets, unread: notified)
        let rows = RowState(
            statuses: statuses, notifications: folding.byRow,
            needsUser: hub.needsUser(statuses, quickActions: quickActions).union(notified),
            notified: notified, attention: Set(store.attentionTargets), snoozedOnGroup: store.snoozedOnGroup)
        func published(_ items: [ProjectItem]) -> [RemoteIndex.Item] {
            items.map { item(for: $0, rows: rows, documents: documents) }
        }
        func published(_ groups: [ReviewGroup]) -> [RemoteIndex.Group] {
            groups.map { group in
                var shown = group
                let targets = store.items(of: group).map(\.target)
                shown.members = targets.map(\.storageKey)
                return RemoteIndex.Group(
                    group: shown, progress: store.progress(of: group),
                    deployable: quickActions.deployable(targets, in: store).map(\.target.storageKey))
            }
        }
        let done = hub.doneProjects(sidebar, quickActions: quickActions)
        var sections = sidebar.groups.map { group in
            var section = RemoteIndex.Section(title: group.project.name, items: published(group.items), lastActivity: group.lastActivity)
            section.projectID = group.id
            section.archived = group.project.archived
            section.isDone = done.contains(group.id)
            section.groups = published(group.reviewGroups)
            section.checkouts = projects.checkouts(of: group)
            return section
        }
        if !sidebar.loose.isEmpty {
            var section = RemoteIndex.Section(title: "Reviews", items: published(sidebar.loose))
            section.groups = published(sidebar.looseReviewGroups)
            sections.append(section)
        }
        let inbox = threads.map { thread in
            let subject = InboxSubject(thread)
            let review = subject.reviewTarget
            let key = review?.storageKey ?? subject.key
            var target: RemoteTarget?
            if case .pullRequest(let ref)? = review { target = .pullRequest(repo: ref.repo, number: ref.number) }
            var entry = RemoteIndex.InboxEntry(
                id: thread.id, title: thread.title, subtitle: "\(thread.location) · \(thread.reasonLabel)", unread: thread.unread,
                url: thread.url, updatedAt: thread.updatedAt, reviewKey: key.flatMap { documents[$0] != nil ? $0 : nil },
                target: target, unreadReplies: review.map(store.replyStore.unreadCount) ?? 0, reason: thread.activityLabel)
            entry.searchFields = thread.searchFields
            entry.claudeActive = hub.isClaudeActive(on: thread)
            entry.foldedWhenArchivedShown = !alwaysInInbox.contains(thread.id)
            return entry
        }
        var index = RemoteIndex(generatedAt: now, macName: PhonePairingStore.macName, sections: sections, inbox: inbox)
        index.checkouts = projects.usedCheckouts
        index.suggestions = projects.suggestions.map {
            RemoteIndex.Suggestion(id: $0.id, name: $0.name, members: $0.members.map(\.key))
        }
        return index
    }

    private func issueDocumentThreads() -> [InboxItem] {
        // Only issues count against the limits; the inbox's PRs have theirs in `targetsToPublish`.
        let issues = phoneInbox(store.allProjects).unfolded.filter { $0.kind == .issue }
        return Self.issueDocumentCandidates(issues, unread: Set(issues.filter(\.unread).map(\.id)))
    }

    /// Prefer unread issue documents and fill remaining slots with read threads up to `issueDocumentLimit`, in inbox order.
    nonisolated static func issueDocumentCandidates<Thread: Identifiable>(_ threads: [Thread], unread: Set<Thread.ID>) -> [Thread] {
        var unreadRoom = unreadIssueDocumentLimit
        var readRoom = max(0, issueDocumentLimit - min(unread.count, unreadIssueDocumentLimit))
        return threads.filter { thread in
            if unread.contains(thread.id) {
                unreadRoom -= 1
                return unreadRoom >= 0
            }
            readRoom -= 1
            return readRoom >= 0
        }
    }

    private func item(for item: ProjectItem, rows: RowState, documents: [String: DocumentRef]) -> RemoteIndex.Item {
        let target = item.target
        let key = target.storageKey
        let snooze = store.snooze(for: target)
        let statuses = rows.statuses[target] ?? []
        var result: RemoteIndex.Item
        switch item {
        case .trial(let trial):
            result = RemoteIndex.Item(
                key: key, target: .trial(trial.id), title: trial.title,
                subtitle: "\(URL(fileURLWithPath: trial.repoPath).lastPathComponent) · \(trial.branch)",
                status: [trial.priority?.title, status(of: target, pullRequest: nil)].compactMap(\.self).joined(separator: " · "),
                needsAttention: rows.attention.contains(target),
                isSnoozed: snooze != nil, snoozedUntil: snooze?.until, headSha: head(of: target, pullRequest: nil),
                url: nil, updatedAt: trial.createdAt, document: documents[key], can: abilities(for: target))
        case .pullRequest(let pr):
            result = RemoteIndex.Item(
                key: key, target: .pullRequest(repo: pr.repo, number: pr.number), title: pr.title,
                subtitle: "\(pr.repo)#\(pr.number)", status: status(of: target, pullRequest: pr),
                needsAttention: rows.attention.contains(target), isSnoozed: snooze != nil, snoozedUntil: snooze?.until,
                headSha: head(of: target, pullRequest: pr), url: pr.url, updatedAt: pr.updatedAt, document: documents[key],
                can: abilities(for: target))
        }
        result.searchFields = item.searchFields
        result.priority = item.priority
        result.stack = store.stacks.slot(of: item)
        result.stackKey = store.stacks.key(of: item)
        result.statuses = statuses
        result.unreadReplies = store.replyStore.unreadCount(for: target)
        result.notified = rows.notified.contains(target)
        let unread = (rows.notifications[target] ?? []).filter(\.unread)
        result.notifications = unread.map(\.activityLabel)
        result.event = unread.first.map { RemoteIndex.Event(url: $0.url, at: $0.updatedAt) }
        result.backFromSnooze = store.isBackFromSnooze(target)
        result.isSnoozedOnGroup = rows.snoozedOnGroup.contains(target)
        result.actionThread = quickActions.latestRun(for: target)?.phoneThread()
        result.isWaiting = SidebarTail.isFolded(statuses, needsUser: rows.needsUser.contains(target))
        return result
    }

    /// The diff the phone will see is the one the Mac loaded; before that, the head the poll reported.
    private func head(of target: ReviewTarget, pullRequest: RemotePR?) -> String? {
        hub.loadedModel(for: target)?.diff?.tip ?? sent.reviews[target]?.head ?? pullRequest?.headOid ?? hub.tips[target]
    }

    private func status(of target: ReviewTarget, pullRequest: RemotePR?) -> String? {
        switch hub.status(for: target) {
        case .replied: return "Claude replied"
        case .newCommits: return "New commits"
        case .waiting: return pullRequest.map(\.statusTitle) ?? "Waiting on Claude"
        case .unreviewed:
            guard let pullRequest else { return "To review" }
            return pullRequest.hasConflicts ? "Conflicts" : pullRequest.statusTitle
        }
    }

    private func abilities(for target: ReviewTarget) -> RemoteIndex.Abilities {
        var can = hub.loadedModel(for: target).map(reviewAbilities) ?? sent.reviews[target]?.can
            ?? reviewAbilities(of: hub.model(for: target))
        can.handled = store.handleablePR(target)?.handled
        can.myTurn = store.markablePR(target)?.myTurn
        can.publish = store.isPublishable(target) && !hub.publishing.contains(target)
            && hub.loadedModel(for: target)?.isPublishing != true
        if let subject = store.quickActionSubject(for: target), !quickActions.isBusy(target) {
            let inProject = store.project(for: target) != nil
            can.quickActions = Self.phoneQuickActions.filter { $0.isAvailable(for: subject, inProject: inProject) }
                .map { RemoteIndex.QuickActionOption(id: $0.rawValue, title: $0.title) }
            can.deploy = can.deploy && QuickAction.deploy.isAvailable(for: subject, inProject: inProject)
        } else {
            can.deploy = false
        }
        return can
    }

    /// What the review's own state allows; the index adds what the store decides.
    private func reviewAbilities(of model: ReviewModel) -> RemoteIndex.Abilities {
        var can = RemoteIndex.Abilities()
        if let conversation = model.conversation.conversation, conversation.state == "OPEN", !conversation.isIssue {
            can.approve = conversation.can.review && !conversation.viewerDidAuthor
        }
        // The Mac's Merge… stays, since its sheet says what blocks the stack; the phone's would only be refused.
        if store.mergePrompt(for: model) != nil, model.conversation.conversation?.blockedBelow.isEmpty != false {
            can.merge = true
            can.autoMerge = store.listedPR(model.target)?.section != .readyToMerge
        }
        can.sendToGitHub = model.canSubmitToGitHub
        can.deploy = ReviewWork(conversation: model.conversation.conversation, handleable: false).canDeploy
        return can
    }

    /// The one-tap quick actions; the ones that take instructions stay on the Mac, and Deploy has its own button.
    static let phoneQuickActions: [QuickAction] = [.fixCI, .addressReviews, .rebase, .updateBase]
}
