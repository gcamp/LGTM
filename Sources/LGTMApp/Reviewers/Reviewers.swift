import Foundation
import Observation

extension ReviewerCandidate {
    init(claude suggestion: SuggestedReviewer) {
        self.init(
            login: suggestion.login, avatarURL: Self.avatarURL(for: suggestion.login), isTeam: suggestion.login.contains("/"),
            reason: suggestion.reason, source: .claude)
    }
}

/// Where picked reviewers go: held on a trial or draft until it is published, or requested on GitHub right away.
enum ReviewerDestination: Hashable {
    case trial(TrialID)
    case draft(PullRequestRef)
    case pullRequest(PullRequestRef)

    static func resolve(_ context: ReviewContext, isDraft: Bool?) -> ReviewerDestination? {
        if let trial = context.trial { return .trial(trial.id) }
        guard let pullRequest = context.pullRequest else { return nil }
        let ref = PullRequestRef(repo: pullRequest.repo, number: pullRequest.number)
        return isDraft ?? pullRequest.isDraft ? .draft(ref) : .pullRequest(ref)
    }

    var holdsReviewers: Bool {
        if case .pullRequest = self { return false }
        return true
    }

    /// Whether the viewer can ask for reviews; true before GitHub said, and for a trial with no PR.
    static func acceptsReviewers(_ conversation: PRConversation?) -> Bool {
        conversation.map { $0.state == "OPEN" && $0.can.requestReviewers } ?? true
    }

    /// The repo whose people can be asked, for search; nil for a trial with no GitHub origin.
    static func repo(of context: ReviewContext) -> String? {
        if let pullRequest = context.pullRequest { return pullRequest.repo }
        return context.trial?.draftRepo
    }
}

/// One review's reviewers: picks held for publishing, changes in flight, and the suggestions for the picker.
@MainActor
@Observable
final class ReviewersModel {
    private(set) var held: [String] = []
    private(set) var changes: [ReviewerChange] = []
    private(set) var claude: [ReviewerCandidate] = []
    private(set) var github: [ReviewerCandidate] = []
    private(set) var maintainers: [ReviewerCandidate] = []
    private(set) var viewer: String?
    private(set) var author: String?
    private(set) var repo: String?
    private(set) var isLoadingSuggestions = false
    var errorMessage: String?
    /// Set by the toolbar's No Reviewer button; the inspector's Reviewers section opens its picker and clears it.
    var pickerRequested = false
    /// Runs a `gh` command; tests replace it.
    @ObservationIgnored var runCommand: @Sendable ([String]) async throws -> Void = { _ = try await Shell.run($0) }
    @ObservationIgnored private var suggestionsLoaded = false
    /// The head `prefetchSuggestions` last ran for; "" when it had none.
    @ObservationIgnored private var prefetchedHead: String?
    /// The last change in line: each waits for the one before, so concurrent `gh pr edit`s can't overwrite each other.
    @ObservationIgnored private var queue: Task<Void, Never>?
    @ObservationIgnored private var sent: Set<ReviewerChange> = []

    /// An inbox PR: nothing is held, people are searched in its repo.
    func prepare(repo: String) {
        self.repo = repo
    }

    /// Reads the held picks and Claude's suggestions from the record.
    func prepare(_ context: ReviewContext) {
        repo = ReviewerDestination.repo(of: context)
        if let trial = context.trial {
            let record = TrialStore.record(trial.id) ?? trial
            claude = (record.suggestedReviewers ?? []).map(ReviewerCandidate.init(claude:))
        }
        readHeld(context.target)
    }

    /// Reads the held picks again, before changing them for a review that isn't on screen.
    func readHeld(_ target: ReviewTarget) {
        held = Self.savedPicks(for: target)
    }

    /// The picks a trial or draft keeps until it is published.
    static func savedPicks(for target: ReviewTarget) -> [String] {
        switch target {
        case .trial(let id): TrialStore.record(id)?.reviewers ?? []
        case .pullRequest(let ref): PullRequestState.load(repo: ref.repo, number: ref.number).reviewers ?? []
        }
    }

    func entries(conversation: PRConversation?, destination: ReviewerDestination?) -> [ReviewerEntry] {
        ReviewerRoster.entries(
            github: conversation?.reviewers ?? [], held: destination?.holdsReviewers == true ? held : [], changes: changes)
    }

    /// Who the picker leaves out: the author, the user, and everyone already listed.
    func excluded(_ entries: [ReviewerEntry], conversation: PRConversation?) -> Set<String> {
        ReviewerRoster.excluded(entries, people: [viewer, author, conversation?.viewer, conversation?.author?.login])
    }

    /// What the phone's Reviewers sheet gets; nil when the viewer can't ask for reviews, or a PR's conversation hasn't loaded.
    func published(_ context: ReviewContext, conversation: PRConversation?) -> RemoteReviewers? {
        guard conversation != nil || context.trial != nil, conversation?.can.update ?? true,
              ReviewerDestination.acceptsReviewers(conversation),
              let destination = ReviewerDestination.resolve(context, isDraft: conversation?.isDraft) else { return nil }
        return RemoteReviewers(
            github: conversation?.reviewers ?? [], held: destination.holdsReviewers ? held : [], holds: destination.holdsReviewers,
            suggestions: ReviewerSuggestions.merge([claude, github, maintainers], excluding: []),
            author: conversation?.author?.login ?? author, viewer: conversation?.viewer ?? viewer, repo: repo)
    }

    /// GitHub's suggestions for the PR, then the files' recent committers when Claude suggested nobody. Retried on the
    /// next open while it finds nobody: a PR seconds old can have neither its files nor its suggestions yet.
    func loadSuggestions(ref: PullRequestRef?, files: [DiffFile]) async {
        guard !isLoadingSuggestions else { return }
        let subject = ref?.waitSubject ?? repo ?? "unknown"
        let started = Date.now
        if suggestionsLoaded {
            return WaitTracker.shared.record(.reviewers, subject, startedAt: started, outcome: .ready, source: .view)
        }
        isLoadingSuggestions = true
        await GitHubWork.$surface.withValue(.reviewers) { await fetchSuggestions(ref: ref, files: files) }
        isLoadingSuggestions = false
        suggestionsLoaded = !claude.isEmpty || !github.isEmpty || !maintainers.isEmpty
        WaitTracker.shared.record(.reviewers, subject, startedAt: started, outcome: .loaded, source: nil)
    }

    /// Suggestions for the phone, once per head and with few requests: the files' committers only when nobody else is
    /// suggested, from the most changed files. The Mac's picker still loads them all.
    func prefetchSuggestions(ref: PullRequestRef?, files: [DiffFile], head: String?) async {
        guard !suggestionsLoaded, !isLoadingSuggestions, claude.isEmpty, prefetchedHead != head ?? "" else { return }
        prefetchedHead = head ?? ""
        let file = head.map { "\(LaunchCache.suggestionsFolder)/\($0)-\(ref.map { String($0.number) } ?? "trial").json" }
        if let file, let known = LaunchCache.load(Suggestions.self, from: file) {
            (viewer, author, github, maintainers) = (known.viewer, known.author, known.github, known.maintainers)
            return
        }
        await GitHubWork.$surface.withValue(.reviewers) { await fetchSuggestions(ref: ref, files: files, forPhone: true) }
        // Nobody found can mean GitHub failed, or that the PR is too new, so it's asked again next launch.
        guard let file, !github.isEmpty || !maintainers.isEmpty else { return }
        LaunchCache.save(Suggestions(viewer: viewer, author: author, github: github, maintainers: maintainers), as: file)
    }

    /// What `prefetchSuggestions` found for a head, kept across launches.
    private struct Suggestions: Codable {
        var viewer: String?
        var author: String?
        var github: [ReviewerCandidate]
        var maintainers: [ReviewerCandidate]
    }

    private func fetchSuggestions(ref: PullRequestRef?, files: [DiffFile], forPhone: Bool = false) async {
        var changed = files.map { ReviewerClient.ChangedFile(path: $0.path, changes: $0.adds + $0.dels) }
        do {
            if let ref {
                let suggestions = try await ReviewerClient.pullRequestSuggestions(ref)
                viewer = suggestions.viewer
                author = suggestions.author
                github = suggestions.suggested
                if !suggestions.files.isEmpty { changed = suggestions.files }
            } else {
                viewer = try await ReviewerClient.viewer()
            }
        } catch {
            NSLog("LGTM: reviewer suggestions failed: \(error.userMessage)")
        }
        guard claude.isEmpty, let repo, !changed.isEmpty, !forPhone || github.isEmpty else { return }
        let excluded = Set([viewer, author].compactMap(\.self))
        let found = await ReviewerClient.maintainers(
            repo: repo, files: changed, excluding: excluded,
            fileLimit: forPhone ? ReviewerClient.phoneMaintainerFileLimit : ReviewerClient.maintainerFileLimit)
        // The picker may have opened meanwhile and loaded the full list.
        if !forPhone || maintainers.isEmpty { maintainers = found }
    }

    func add(_ candidate: ReviewerCandidate, to destination: ReviewerDestination, conversation: ConversationModel) async {
        errorMessage = nil
        switch destination {
        case .trial, .draft:
            guard !held.contains(where: { $0.lowercased() == candidate.id }) else { return }
            saveHeld(held + [candidate.login], for: destination)
        case .pullRequest(let ref):
            let actor = GitHubActor(login: candidate.login, isBot: false, avatarURL: candidate.avatarURL)
            await apply(.add(actor), on: ref, conversation: conversation)
        }
    }

    /// A held pick is just forgotten; anyone else is a request on GitHub, the PR's or the draft a trial mirrors.
    func remove(_ login: String, from destination: ReviewerDestination, ref: PullRequestRef?, conversation: ConversationModel) async {
        errorMessage = nil
        if destination.holdsReviewers, held.contains(login) {
            saveHeld(held.filter { $0 != login }, for: destination)
        } else if let ref {
            await apply(.remove(login), on: ref, conversation: conversation)
        }
    }

    func rerequest(_ login: String, on ref: PullRequestRef, conversation: ConversationModel) async {
        errorMessage = nil
        await apply(.rerequest(login), on: ref, conversation: conversation)
    }

    private func apply(_ change: ReviewerChange, on ref: PullRequestRef, conversation: ConversationModel) async {
        await apply(change, on: ref) { await conversation.load(ref) }
    }

    /// Shows the change at once and runs it after those before it; the refreshed conversation replaces it, a failure
    /// rolls it back.
    func apply(_ change: ReviewerChange, on ref: PullRequestRef, refresh: @escaping @MainActor () async -> Void) async {
        changes.append(change)
        let previous = queue
        let turn = Task { await previous?.value; await send(change, on: ref, refresh: refresh) }
        queue = turn
        await turn.value
    }

    /// Adds still waiting go in the same request; a change an earlier batch already sent is skipped.
    private func send(_ change: ReviewerChange, on ref: PullRequestRef, refresh: @MainActor () async -> Void) async {
        guard changes.contains(change), !sent.contains(change) else { return }
        let batch = change.isAdd ? changes.filter { $0.isAdd && !sent.contains($0) } : [change]
        sent.formUnion(batch)
        do {
            try await Self.perform(batch, on: ref, dryRun: GitHubWrites.dryRun, run: runCommand)
        } catch {
            settle(batch)
            let logins = batch.map(\.login).formatted(.list(type: .and))
            errorMessage = "Couldn't \(change.verb) \(logins): \(error.userMessage)"
            return
        }
        guard !GitHubWrites.dryRun else { return }
        await refresh()
        settle(batch)
    }

    private func settle(_ batch: [ReviewerChange]) {
        changes.removeAll(where: batch.contains)
        sent.subtract(batch)
    }

    @concurrent private static func perform(
        _ batch: [ReviewerChange], on ref: PullRequestRef, dryRun: Bool, run: @Sendable ([String]) async throws -> Void
    ) async throws {
        let args: [String]
        switch batch.first {
        case .add:
            args = ReviewerCommands.add(batch.map(\.login), number: ref.number, repo: ref.repo)
        case .remove(let login):
            args = ReviewerCommands.remove([login], number: ref.number, repo: ref.repo)
        case .rerequest(let login):
            let ids = try await ReviewerClient.ids(ref, login: login)
            args = ReviewerCommands.rerequest(pullRequestId: ids.pullRequest, userId: ids.user)
        case nil:
            return
        }
        if dryRun {
            GitHubWrites.printSkipped(args)
        } else {
            try await run(args)
        }
    }

    private func saveHeld(_ logins: [String], for destination: ReviewerDestination) {
        let stored = logins.isEmpty ? nil : logins
        do {
            switch destination {
            case .trial(let id):
                guard var trial = TrialStore.record(id) else { throw ReviewError.missingTrial(id) }
                trial.reviewers = stored
                try TrialStore.save(trial)
            case .draft(let ref):
                var state = PullRequestState.load(repo: ref.repo, number: ref.number)
                state.reviewers = stored
                try state.save(repo: ref.repo, number: ref.number)
            case .pullRequest:
                return
            }
            held = logins
        } catch {
            errorMessage = error.userMessage
        }
    }
}

/// Search results per repo and query, shared by every review; owners that aren't organizations are remembered.
@MainActor
final class ReviewerDirectory {
    static let shared = ReviewerDirectory()

    private var results: [String: [ReviewerCandidate]] = [:]
    private var orgsWithoutTeams: Set<String> = []
    private var everyone: [String: Listing] = [:]
    private var teams: [String: (teams: [ReviewerCandidate], checkedAt: Date)] = [:]
    /// A repo's people as last listed, kept across launches; nil people when GitHub refused.
    private struct Listing: Codable {
        var people: RemotePeople?
        var checkedAt: Date
    }

    private static let peopleAge: TimeInterval = 86_400
    private static let retryAge: TimeInterval = 900

    /// Everyone who can be asked in `repo`, for the phone to search on its own; fetched again after a day.
    func people(in repo: String) async -> RemotePeople? {
        let key = repo.lowercased()
        let file = "\(LaunchCache.peopleFolder)/\(key.replacingOccurrences(of: "/", with: "~")).json"
        if everyone[key] == nil { everyone[key] = LaunchCache.load(Listing.self, from: file) }
        if let known = everyone[key], -known.checkedAt.timeIntervalSinceNow < (known.people == nil ? Self.retryAge : Self.peopleAge) {
            return known.people
        }
        do {
            let (viewer, users) = try await ReviewerClient.allUsers(repo: repo)
            let teams = await allTeams(org: GitHubRepo.split(repo)?.owner.lowercased())
            let listing = Listing(people: RemotePeople(repo: repo, viewer: viewer, people: users + teams), checkedAt: .now)
            everyone[key] = listing
            LaunchCache.save(listing, as: file)
        } catch {
            NSLog("LGTM: listing the people of \(repo) failed: \(error.userMessage)")
            // Keep the last list, and don't ask on every publish while GitHub refuses.
            everyone[key] = Listing(people: everyone[key]?.people, checkedAt: .now)
        }
        return everyone[key]?.people
    }

    /// An organization's teams, shared by its repos; none for a personal account.
    private func allTeams(org: String?) async -> [ReviewerCandidate] {
        guard let org, !orgsWithoutTeams.contains(org) else { return [] }
        if let known = teams[org], -known.checkedAt.timeIntervalSinceNow < Self.peopleAge { return known.teams }
        do {
            let found = try await ReviewerClient.searchTeams(org: org, query: "", limit: 100)
            teams[org] = (found, .now)
            return found
        } catch {
            if ReviewerClient.isNotAnOrganization(error) { orgsWithoutTeams.insert(org) }
            NSLog("LGTM: listing the teams of \(org) failed: \(error.userMessage)")
            return teams[org]?.teams ?? []
        }
    }

    func search(repo: String, query: String) async -> [ReviewerCandidate] {
        let key = "\(repo.lowercased())\n\(query.lowercased())"
        if let cached = results[key] { return cached }
        async let users = try? ReviewerClient.searchUsers(repo: repo, query: query)
        var teams: [ReviewerCandidate] = []
        if let org = GitHubRepo.split(repo)?.owner.lowercased(), !orgsWithoutTeams.contains(org) {
            do {
                teams = try await ReviewerClient.searchTeams(org: org, query: query)
            } catch {
                // Only a personal account is final; anything else (network, auth) is retried on the next search.
                if ReviewerClient.isNotAnOrganization(error) { orgsWithoutTeams.insert(org) }
                NSLog("LGTM: team search in \(org) failed: \(error.userMessage)")
                return await users ?? []
            }
        }
        guard let users = await users else { return teams }
        results[key] = users + teams
        return users + teams
    }
}
