import Foundation

/// Publishes what the phone reads: the index of the sidebar and inbox, and a document per review, uploading only what changed.
@MainActor
final class RemotePublisher {
    /// A diff bigger than this goes without its patch; the phone still shows the conversation.
    static let maxPatchBytes = 5_000_000

    private let store: AppStore
    private let hub: ReviewHub
    private let quickActions: QuickActionRunner
    /// The hash of each document on the relay, by id; nil until read back from the relay after launch or pairing.
    private var uploaded: [String: String]?

    init(store: AppStore, hub: ReviewHub, quickActions: QuickActionRunner) {
        self.store = store
        self.hub = hub
        self.quickActions = quickActions
    }

    /// Forgets what was uploaded, e.g. after pairing again, so the next publish compares with the relay afresh.
    func reset() {
        uploaded = nil
    }

    /// Loads what changed since the last publish, then uploads changed documents, drops gone ones and writes the index.
    func publish(to channel: SyncChannel) async throws {
        var uploaded: [String: String]
        if let known = self.uploaded {
            uploaded = known
        } else {
            uploaded = Dictionary(try await channel.client.documents().map { ($0.id, $0.hash) }, uniquingKeysWith: { first, _ in first })
        }
        var published: [String: DocumentRef] = [:]
        for target in targetsToPublish() {
            guard let review = await reviewDocument(for: target) else { continue }
            let id = DocumentID.review(review.key)
            let (plaintext, hash) = try channel.encode(review)
            if uploaded[id] != hash {
                try await channel.putDocument(id, plaintext: plaintext, hash: hash)
                uploaded[id] = hash
            }
            published[review.key] = DocumentRef(id: id, hash: hash)
        }
        let kept = Set(published.values.map(\.id)).union([DocumentID.index])
        for id in uploaded.keys where !kept.contains(id) {
            try await channel.client.deleteDocument(id)
            uploaded[id] = nil
        }
        let (plaintext, hash) = try channel.encode(index(documents: published))
        if uploaded[DocumentID.index] != hash {
            try await channel.putDocument(DocumentID.index, plaintext: plaintext, hash: hash)
            uploaded[DocumentID.index] = hash
        }
        self.uploaded = uploaded
    }

    // MARK: - Which reviews

    private var sidebarItems: [ProjectItem] {
        let sidebar = store.sidebar
        return sidebar.groups.flatMap(\.items) + sidebar.loose
    }

    /// The sidebar's unsnoozed reviews, those needing the user first, then the unread inbox's PRs, capped.
    func targetsToPublish() -> [ReviewTarget] {
        let attention = Set(store.attentionTargets)
        let sidebar = sidebarItems.map(\.target).filter { !store.isSnoozed($0) }
        let inbox = store.unreadInbox.compactMap { InboxSubject($0).reviewTarget }
        var seen: Set<ReviewTarget> = []
        let ordered = sidebar.filter(attention.contains) + sidebar.filter { !attention.contains($0) } + inbox
        return Array(ordered.filter { seen.insert($0).inserted }.prefix(PhonePreferences.publishedReviewLimit))
    }

    // MARK: - Review documents

    /// Brings the review's diff and conversation up to date the way prefetching does, then renders what the page would get.
    private func reviewDocument(for target: ReviewTarget) async -> RemoteReview? {
        let model = hub.model(for: target)
        await GitHubWork.$purpose.withValue(.prefetch) { await refresh(model) }
        return Self.document(
            model: model, header: ReviewHeader(model: model, store: store, hub: hub, inboxItem: inboxItem(for: target)).header,
            hidingWhitespace: UserDefaults.standard.object(forKey: Preferences.hidesWhitespaceKey) as? Bool
                ?? Preferences.defaultHidesWhitespace)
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
        await model.conversation.loadIfStale(ref, updatedAt: listed?.updatedAt ?? inboxItem(for: model.target)?.updatedAt)
    }

    private func inboxItem(for target: ReviewTarget) -> InboxItem? {
        guard store.sidebarItem(target) == nil else { return nil }
        return store.inbox.first { InboxSubject($0).reviewTarget == target }
    }

    /// What `DiffWebView` hands the page for the review, as JSON; nil when nothing has loaded.
    static func document(model: ReviewModel, header: DiffHeader?, hidingWhitespace: Bool) -> RemoteReview? {
        let key = model.target.storageKey
        var diff = model.document(for: .changes, hidingWhitespace: hidingWhitespace)
            ?? model.document(for: .conversation, hidingWhitespace: hidingWhitespace)
        diff?.viewState = nil
        let omitted = (diff?.patch?.utf8.count ?? 0) > maxPatchBytes
        if omitted { diff?.patch = nil }
        let timeline = model.pullRequestRef == nil ? nil : model.conversation.document(key: key)
        guard diff != nil || timeline?.conversation != nil else { return nil }
        let timelineEncoder = JSONEncoder()
        timelineEncoder.dateEncodingStrategy = .millisecondsSince1970
        return RemoteReview(
            key: key, headSha: model.diff?.tip, diff: diff.flatMap { try? JSONValue(encoding: $0) },
            header: header.flatMap { try? JSONValue(encoding: $0) },
            timeline: timeline.flatMap { try? JSONValue(encoding: $0, encoder: timelineEncoder) }, diffOmitted: omitted)
    }

    // MARK: - Index

    func index(documents: [String: DocumentRef], now: Date = .now) -> RemoteIndex {
        let sidebar = store.sidebar
        var sections = sidebar.groups.map { group in
            RemoteIndex.Section(title: group.project.name, items: group.items.map { item(for: $0, documents: documents) })
        }
        if !sidebar.loose.isEmpty {
            sections.append(RemoteIndex.Section(title: "Reviews", items: sidebar.loose.map { item(for: $0, documents: documents) }))
        }
        let inbox = store.inboxList.prefix(30).map { thread in
            let review = InboxSubject(thread).reviewTarget
            let key = review?.storageKey
            var target: RemoteTarget?
            if case .pullRequest(let ref)? = review { target = .pullRequest(repo: ref.repo, number: ref.number) }
            return RemoteIndex.InboxEntry(
                id: thread.id, title: thread.title, subtitle: "\(thread.location) · \(thread.reasonLabel)", unread: thread.unread,
                url: thread.url, updatedAt: thread.updatedAt, reviewKey: key.flatMap { documents[$0] != nil ? $0 : nil },
                target: target)
        }
        return RemoteIndex(generatedAt: now, macName: PhonePairingStore.macName, sections: sections, inbox: Array(inbox))
    }

    private func item(for item: ProjectItem, documents: [String: DocumentRef]) -> RemoteIndex.Item {
        let target = item.target
        let key = target.storageKey
        let snooze = store.snooze(for: target)
        switch item {
        case .trial(let trial):
            return RemoteIndex.Item(
                key: key, target: .trial(trial.id), title: trial.title,
                subtitle: "\(URL(fileURLWithPath: trial.repoPath).lastPathComponent) · \(trial.branch)",
                status: status(of: target, pullRequest: nil), needsAttention: store.attentionTargets.contains(target),
                isSnoozed: snooze != nil, snoozedUntil: snooze?.until, headSha: head(of: target, pullRequest: nil),
                url: nil, updatedAt: trial.createdAt, document: documents[key], can: abilities(for: target))
        case .pullRequest(let pr):
            return RemoteIndex.Item(
                key: key, target: .pullRequest(repo: pr.repo, number: pr.number), title: pr.title,
                subtitle: "\(pr.repo)#\(pr.number)", status: status(of: target, pullRequest: pr),
                needsAttention: store.attentionTargets.contains(target), isSnoozed: snooze != nil, snoozedUntil: snooze?.until,
                headSha: head(of: target, pullRequest: pr), url: pr.url, updatedAt: pr.updatedAt, document: documents[key],
                can: abilities(for: target))
        }
    }

    /// The diff the phone will see is the one the Mac loaded; before that, the head the poll reported.
    private func head(of target: ReviewTarget, pullRequest: RemotePR?) -> String? {
        hub.model(for: target).diff?.tip ?? pullRequest?.headOid ?? hub.tips[target]
    }

    private func status(of target: ReviewTarget, pullRequest: RemotePR?) -> String? {
        switch hub.status(for: target) {
        case .replied: return "Claude replied"
        case .newCommits: return "New commits"
        case .waiting: return pullRequest.map(\.section.title) ?? "Waiting on Claude"
        case .unreviewed:
            guard let pullRequest else { return "To review" }
            return pullRequest.hasConflicts ? "Conflicts" : pullRequest.section.title
        }
    }

    private func abilities(for target: ReviewTarget) -> RemoteIndex.Abilities {
        var can = RemoteIndex.Abilities()
        let model = hub.model(for: target)
        if let conversation = model.conversation.conversation, conversation.state == "OPEN", !conversation.isIssue {
            can.approve = conversation.can.review && !conversation.viewerDidAuthor
        }
        if store.mergePrompt(for: model) != nil {
            can.merge = true
            can.autoMerge = store.listedPR(target)?.section != .readyToMerge
        }
        can.handled = store.handleablePR(target)?.handled
        can.sendToGitHub = model.canSubmitToGitHub
        if let subject = store.quickActionSubject(for: target), !quickActions.isBusy(target) {
            let inProject = store.project(for: target) != nil
            can.quickActions = Self.phoneQuickActions.filter { $0.isAvailable(for: subject, inProject: inProject) }
                .map { RemoteIndex.QuickActionOption(id: $0.rawValue, title: $0.title) }
        }
        return can
    }

    /// The one-tap quick actions; the ones that take instructions or deploy stay on the Mac.
    static let phoneQuickActions: [QuickAction] = [.fixCI, .addressReviews, .rebase, .updateBase]
}
