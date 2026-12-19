import SwiftUI

/// Opens the merge sheet for a listed PR.
struct MergePrompt: Identifiable, Hashable {
    var repo: String
    var number: Int
    var title: String
    var id: String { "\(repo)#\(number)" }
    var ref: PullRequestRef { PullRequestRef(repo: repo, number: number) }
}

extension AppStore {
    /// The listed PR behind a review when merging is worth offering: not a draft, no conflicts.
    func mergeablePR(_ target: ReviewTarget) -> RemotePR? {
        listedPR(target).flatMap { !$0.isDraft && !$0.hasConflicts ? $0 : nil }
    }

    /// Merge… for a review: a listed PR, else an open PR its conversation says the viewer can merge, e.g. from the inbox.
    func mergePrompt(for model: ReviewModel) -> MergePrompt? {
        if let pr = mergeablePR(model.target) { return MergePrompt(repo: pr.repo, number: pr.number, title: pr.title) }
        guard listedPR(model.target) == nil, let ref = model.pullRequestRef, let conversation = model.conversation.conversation,
              conversation.can.merge, conversation.state == "OPEN", !conversation.isDraft, conversation.mergeable != "CONFLICTING"
        else { return nil }
        return MergePrompt(repo: ref.repo, number: ref.number, title: conversation.title)
    }

    func promptMerge(_ pr: RemotePR) {
        mergePrompt = MergePrompt(repo: pr.repo, number: pr.number, title: pr.title)
    }

    /// A PR that may not be listed, e.g. someone else's opened from the inbox.
    func promptMerge(_ ref: PullRequestRef, title: String) {
        mergePrompt = MergePrompt(repo: ref.repo, number: ref.number, title: title)
    }

    /// Drops a merged PR from the lists now; the next poll would only catch up once search does.
    func noteMerged(_ id: RemotePR.ID) {
        mergedPRs.insert(id)
        RecentMerges.invalidate()
        remotePRs.removeAll { $0.id == id }
    }
}

/// The merge sheet's state: the repo's settings, the user's choices and the merge's progress.
@MainActor
@Observable
final class MergeModel {
    enum Phase: Equatable {
        case loading, ready, merging(auto: Bool), done(String), failed(String)
    }

    let prompt: MergePrompt
    private(set) var info: MergeInfo?
    private(set) var cleanups: [LocalCleanup] = []
    /// The head each cleanup's PR is at, which its worktree must match to go.
    private var cleanupHeads: [LocalCleanup: String] = [:]
    var phase = Phase.loading
    var method = MergeMethod.squash
    var subject = ""
    var body = ""
    var deleteBranch = true
    var removeWorktree = true
    /// An empty body leaves GitHub's default (the commit messages) when the repo squashes that way.
    private(set) var bodyDefaultsToCommits = false
    /// A prefetched copy is shown but its cleanups, or a fresh copy if it's old, haven't arrived yet.
    private(set) var isConfirming = false
    /// Who was fetching the info when the sheet opened, and who fetched the copy shown, for the wait telemetry.
    private(set) var loadingFor: GitHubWork.Purpose?
    private(set) var loadedBy: GitHubWork.Purpose?
    private var fetchedAt: Date?
    private let cache: MergeInfoCache
    private let findCleanups: CleanupFinder

    typealias CleanupFinder = @Sendable (_ repo: String, _ branch: String, _ headOid: String) async -> [LocalCleanup]

    init(prompt: MergePrompt, cache: MergeInfoCache = .shared, findCleanups: @escaping CleanupFinder = LocalCleanup.find) {
        self.prompt = prompt
        self.cache = cache
        self.findCleanups = findCleanups
        if let entry = cache.entry(for: prompt.ref) {
            apply(entry.info)
            loadedBy = entry.source
            fetchedAt = entry.fetchedAt
            isConfirming = true
            phase = .ready
        } else if cache.isFetching(prompt.ref) {
            loadingFor = .prefetch
        }
    }

    var hasFailed: Bool { if case .failed = phase { true } else { false } }
    var canMerge: Bool { phase == .ready && info?.assessment.canMergeNow == true }
    var canAutoMerge: Bool { phase == .ready && info?.offersAutoMerge == true }
    var isFinished: Bool { if case .done = phase { true } else { false } }
    /// Set once the PR is merged, not when auto-merge was only turned on.
    private(set) var didMerge = false
    /// A merge with nothing left to read, e.g. no worktree cleanup that failed, closes the sheet by itself.
    private(set) var closesItself = false

    func load() async {
        if info != nil {
            if isConfirming { await confirm() }
            return
        }
        guard phase == .loading else { return }
        do {
            let entry = try await cache.fetch(prompt.ref)
            apply(entry.info)
            loadedBy = entry.source
            fetchedAt = entry.fetchedAt
            await addCleanups(entry.info)
            phase = .ready
        } catch {
            phase = .failed(error.userMessage)
        }
    }

    /// Finds the prefetched copy's cleanups, then fetches again; merging waits for that only when the copy is old.
    private func confirm() async {
        defer { isConfirming = false }
        guard let shown = info else { return }
        await addCleanups(shown)
        if let fetchedAt, Date.now.timeIntervalSince(fetchedAt) < MergeInfoCache.trustedAge { isConfirming = false }
        guard let fresh = try? await cache.fetch(prompt.ref).info, fresh != shown, phase == .ready, info == shown else { return }
        if Prefill(shown) == Prefill(model: self) { apply(fresh) } else { info = fresh }
        if Self.heads(fresh).elementsEqual(Self.heads(shown), by: { $0.branch == $1.branch && $0.oid == $1.oid }) { return }
        cleanups = []
        cleanupHeads = [:]
        await addCleanups(fresh)
    }

    private static func heads(_ info: MergeInfo) -> [(branch: String, oid: String)] {
        [(branch: info.headRef, oid: info.headOid)]
            + info.stackBelow.compactMap { entry in entry.headOid.map { (branch: entry.headRef, oid: $0) } }
    }

    /// LGTM's worktrees for every PR the merge lands.
    private func addCleanups(_ info: MergeInfo) async {
        for head in Self.heads(info) {
            for cleanup in await findCleanups(info.repo, head.branch, head.oid) {
                cleanups.append(cleanup)
                cleanupHeads[cleanup] = head.oid
            }
        }
    }

    /// The method and squash message GitHub's merge box would start with, or the ones the sheet holds now.
    private struct Prefill: Equatable {
        var method: MergeMethod
        var subject: String
        var body: String
        var bodyDefaultsToCommits: Bool

        init(_ info: MergeInfo) {
            method = info.settings.defaultMethod ?? .squash
            subject = info.settings.squashSubject(title: info.title, number: info.number, onlyCommit: info.onlyCommit)
            let squashBody = info.settings.squashBody(prBody: info.body)
            body = squashBody ?? ""
            bodyDefaultsToCommits = squashBody == nil
        }

        @MainActor init(model: MergeModel) {
            method = model.method
            subject = model.subject
            body = model.body
            bodyDefaultsToCommits = model.bodyDefaultsToCommits
        }
    }

    /// Prefills the method and squash message the way GitHub's merge box would.
    func apply(_ info: MergeInfo) {
        self.info = info
        let prefill = Prefill(info)
        method = prefill.method
        subject = prefill.subject
        body = prefill.body
        bodyDefaultsToCommits = prefill.bodyDefaultsToCommits
    }

    func request(auto: Bool) -> MergeRequest? {
        guard let info else { return nil }
        return MergeRequest(
            repo: info.repo, number: info.number, method: method, deleteBranch: deleteBranch, subject: subject,
            body: bodyDefaultsToCommits && body.isEmpty ? nil : body, auto: auto, headOid: info.headOid)
    }

    func merge(auto: Bool, store: AppStore, poller: PRPoller) async {
        guard let info, !isConfirming else { return }
        if info.mergesStack {
            await mergeStack(info, store: store, poller: poller)
            return
        }
        guard let request = request(auto: auto) else { return }
        phase = .merging(auto: auto)
        do {
            if GitHubWrites.dryRun {
                GitHubWrites.printSkipped(request.arguments)
            } else {
                try await Shell.run(request.arguments)
            }
        } catch {
            phase = .failed(error.userMessage)
            return
        }
        if auto {
            phase = .done("Auto-merge is on: GitHub merges #\(info.number) once what blocks it clears.")
            return
        }
        await finish(merged: [info.number], message: "Merged #\(info.number) into \(info.status.baseRef).", store: store, poller: poller)
    }

    /// GitHub merges the stack in the background; this waits for it to merge, queue or fail.
    private func mergeStack(_ info: MergeInfo, store: AppStore, poller: PRPoller) async {
        let request = StackMergeRequest(repo: info.repo, number: info.number, method: method)
        let numbers = info.stackBelow.map(\.number) + [info.number]
        let names = numbers.map { "#\($0)" }.formatted()
        phase = .merging(auto: false)
        let result: StackMergeResult
        if GitHubWrites.dryRun {
            GitHubWrites.printSkipped(request.arguments)
            result = StackMergeResult(status: .merged)
        } else {
            do {
                result = try await request.run()
            } catch {
                phase = .failed(error.userMessage)
                return
            }
        }
        switch result.status {
        case .merged:
            await finish(merged: numbers, message: "Merged \(names) into \(info.mergeBase).", store: store, poller: poller)
        case .enqueued:
            phase = .done("Added \(names) to \(info.mergeBase)’s merge queue.")
        case .pending:
            phase = .done("GitHub is still merging \(names); it finishes in the background.")
        case .failed:
            phase = .failed(result.details?.message ?? "GitHub couldn’t merge \(names).")
        }
    }

    private func finish(merged numbers: [Int], message: String, store: AppStore, poller: PRPoller) async {
        guard let info else { return }
        for number in numbers { store.noteMerged(PullRequestRef(repo: info.repo, number: number).key) }
        didMerge = true
        var message = message
        var cleanedUp = true
        if removeWorktree {
            for cleanup in cleanups {
                let (outcome, removed) = await remove(cleanup, headOid: cleanupHeads[cleanup] ?? info.headOid)
                message += " " + outcome
                cleanedUp = cleanedUp && removed
            }
        }
        closesItself = cleanedUp
        phase = .done(GitHubWrites.dryRun ? message + " (dry run)" : message)
        if !GitHubWrites.dryRun { await poller.refresh() }
    }

    /// What to tell the user, and whether the worktree is gone.
    private func remove(_ cleanup: LocalCleanup, headOid: String) async -> (String, Bool) {
        if GitHubWrites.dryRun {
            for command in cleanup.commands { GitHubWrites.printSkipped(command, in: cleanup.clone) }
            return ("Removed \(cleanup.worktreeName).", true)
        }
        do {
            try await cleanup.remove(headOid: headOid)
            return ("Removed \(cleanup.worktreeName) and its local branch.", true)
        } catch {
            return (error.userMessage, false)
        }
    }
}

/// Confirms a merge: method, squash message, branch deletion, local cleanup and what stands in the way.
struct MergeSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(PRPoller.self) private var poller
    @Environment(\.dismiss) private var dismiss
    @State private var model: MergeModel
    @State private var celebrations = 0

    init(prompt: MergePrompt) {
        _model = State(initialValue: MergeModel(prompt: prompt))
    }

    init(model: MergeModel) {
        _model = State(initialValue: model)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(heading).font(.headline)
                Text("\(model.info?.title ?? model.prompt.title) · \(model.prompt.repo)")
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            if let info = model.info, info.mergesStack { stackList(info) }
            if let info = model.info {
                options(info)
                Divider()
                blockers(info)
            } else if model.phase == .loading {
                ProgressView("Reading the repo’s merge settings…").controlSize(.small)
            }
            footer
        }
        .padding(20)
        .frame(width: 560)
        .task { await model.load() }
        .waitTelemetry(
            .merge, subject: model.prompt.id, ready: model.phase != .loading, failed: model.hasFailed, loading: model.loadingFor,
            loadedBy: model.loadedBy)
        .task(id: model.didMerge) {
            guard model.didMerge else { return }
            if !GitHubWrites.dryRun { NSSound(named: "Glass")?.play() }
            try? await Task.sleep(for: .milliseconds(150))
            celebrations += 1
        }
        .task(id: model.closesItself) {
            guard model.closesItself else { return }
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { dismiss() }
        }
    }

    private var heading: String {
        let number = "#\(String(model.prompt.number))"
        guard let info = model.info else { return "Merge \(number)?" }
        switch info.stackBelow.count {
        case 0: return "Merge \(number) into \(info.mergeBase)?"
        case 1: return "Merge \(number) and the PR below it into \(info.mergeBase)?"
        case let count: return "Merge \(number) and the \(count) PRs below it into \(info.mergeBase)?"
        }
    }

    /// The stack's PRs the merge lands, top first as GitHub lists them.
    private func stackList(_ info: MergeInfo) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(info.stackBelow.reversed(), id: \.number) { entry in
                Label {
                    Text(verbatim: "#\(entry.number) \(entry.title)").lineLimit(1).truncationMode(.tail)
                } icon: {
                    GlyphImage(entry.isDraft ? Octicon.gitPullRequestDraft.symbol : Octicon.gitPullRequest.symbol)
                        .foregroundStyle(entry.isDraft ? .secondary : Color.statusGreen)
                }
            }
            Text("GitHub merges them together, bottom first, or none of them.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .font(.callout)
    }

    @ViewBuilder private func options(_ info: MergeInfo) -> some View {
        @Bindable var model = model
        let editable = model.phase == .ready
        Picker("Method", selection: $model.method) {
            ForEach(info.settings.allowed, id: \.self) { method in Text(method.title).tag(method) }
        }
        .pickerStyle(.menu)
        .fixedSize()
        .disabled(!editable || info.settings.allowed.count < 2)
        if info.mergesStack {
            Text("GitHub writes the commit messages.").font(.caption).foregroundStyle(.secondary)
        } else {
            messageOptions(info)
        }
        VStack(alignment: .leading, spacing: 4) {
            if info.mergesStack {
                Text(info.settings.deleteBranchOnMerge
                    ? "The repo deletes the merged branches itself." : "The stack merge has no option to delete the branches.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Toggle("Delete \(info.headRef) on GitHub", isOn: $model.deleteBranch)
                if info.settings.deleteBranchOnMerge {
                    Text("The repo also deletes merged branches itself.").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let cleanup = model.cleanups.first, model.cleanups.count == 1 {
                Toggle("Remove the worktree \(cleanup.worktreeName) and the local branch", isOn: $model.removeWorktree)
                    .help(cleanup.worktree)
            } else if !model.cleanups.isEmpty {
                Toggle(
                    "Remove the worktrees \(model.cleanups.map(\.worktreeName).formatted()) and their local branches",
                    isOn: $model.removeWorktree)
                    .help(model.cleanups.map(\.worktree).joined(separator: "\n"))
            }
        }
        .disabled(!editable)
    }

    /// The squash message, or what GitHub writes for the other methods.
    @ViewBuilder private func messageOptions(_ info: MergeInfo) -> some View {
        @Bindable var model = model
        let editable = model.phase == .ready
        switch model.method {
        case .squash:
            VStack(alignment: .leading, spacing: 6) {
                TextField("Commit title", text: $model.subject)
                TextEditor(text: $model.body)
                    .font(.callout)
                    .frame(height: 110)
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .background(.background.secondary, in: .rect(cornerRadius: 6))
                    .overlay(alignment: .topLeading) {
                        if model.body.isEmpty {
                            Text(model.bodyDefaultsToCommits ? "Empty keeps GitHub’s default: the commit messages" : "No description")
                                .foregroundStyle(.tertiary)
                                .padding(9)
                                .allowsHitTesting(false)
                        }
                    }
            }
            .disabled(!editable)
        case .merge:
            Text("GitHub writes the merge commit’s message.").font(.caption).foregroundStyle(.secondary)
        case .rebase:
            Text("Each commit lands on \(info.status.baseRef) as is.").font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func blockers(_ info: MergeInfo) -> some View {
        let assessment = info.assessment
        VStack(alignment: .leading, spacing: 6) {
            if assessment.blockers.isEmpty {
                row("Checks pass and nothing blocks the merge.", symbol: "checkmark.circle.fill", color: .statusGreen)
            }
            ForEach(assessment.blockers, id: \.self) { blocker in
                if blocker.blocking {
                    row(blocker.message, symbol: "xmark.octagon.fill", color: .red)
                } else {
                    row(blocker.message, symbol: "exclamationmark.triangle.fill", color: .orange)
                }
            }
            if info.autoMergeEnabled {
                row("Auto-merge is already on.", symbol: "clock.arrow.circlepath", color: .secondary)
            } else if info.offersAutoMerge {
                row("Merge when ready turns on auto-merge: GitHub merges once these clear.", symbol: "clock.arrow.circlepath",
                    color: .secondary)
            }
        }
        .font(.callout)
    }

    private func row(_ text: String, symbol: String, color: Color) -> some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            GlyphImage(symbol).foregroundStyle(color)
        }
    }

    @ViewBuilder private var footer: some View {
        switch model.phase {
        case .merging(let auto):
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(auto ? "Turning on auto-merge…" : "Merging…").foregroundStyle(.secondary)
            }
        case .done(let message):
            if model.didMerge {
                Label {
                    Text(message).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.title2)
                        .foregroundStyle(.purple)
                        .symbolEffect(.bounce, options: .nonRepeating, value: celebrations)
                }
            } else {
                row(message, symbol: Octicon.gitMerge.symbol, color: .purple)
            }
        case .failed(let message):
            row(message, symbol: "exclamationmark.triangle.fill", color: .red).textSelection(.enabled)
        case .loading, .ready:
            EmptyView()
        }
        HStack {
            Spacer()
            if model.isFinished {
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            } else {
                if model.isConfirming {
                    ProgressView().controlSize(.small).help("Checking GitHub for changes since this was loaded")
                }
                Button("Cancel", role: .cancel) { dismiss() }
                if model.canAutoMerge {
                    Button("Merge When Ready") { Task { await model.merge(auto: true, store: store, poller: poller) } }
                        .disabled(model.isConfirming)
                }
                Button("Merge", action: merge)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(model.canMerge ? .defaultAction : nil)
                    .background {
                        Button("", action: merge)
                            .keyboardShortcut(.return, modifiers: .command)
                            .opacity(0)
                            .accessibilityHidden(true)
                    }
                    .disabled(!model.canMerge || model.isConfirming)
            }
        }
    }

    private func merge() {
        Task {
            guard model.canMerge, !model.isConfirming else { return }
            await model.merge(auto: false, store: store, poller: poller)
        }
    }
}
