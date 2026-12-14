import Foundation
import Observation

/// Someone the Add Reviewer picker offers: a user login, or a team as "org/slug".
struct ReviewerCandidate: Hashable, Sendable, Identifiable {
    enum Source: Hashable, Sendable {
        case claude, github, maintainer, search
    }

    var login: String
    var name: String?
    var avatarURL: String?
    var isTeam: Bool
    var reason: String?
    var source: Source

    var id: String { login.lowercased() }

    /// GitHub serves any user's avatar at this address; teams have none.
    static func avatarURL(for login: String) -> String? {
        login.contains("/") ? nil : "https://github.com/\(login).png?size=48"
    }

    init(login: String, name: String? = nil, avatarURL: String? = nil, isTeam: Bool = false, reason: String? = nil, source: Source) {
        self.login = login
        self.name = name
        self.avatarURL = avatarURL
        self.isTeam = isTeam
        self.reason = reason
        self.source = source
    }

    init(claude suggestion: SuggestedReviewer) {
        self.init(
            login: suggestion.login, avatarURL: Self.avatarURL(for: suggestion.login), isTeam: suggestion.login.contains("/"),
            reason: suggestion.reason, source: .claude)
    }

    /// A later source naming the same person can still supply their name and picture.
    mutating func fill(from other: ReviewerCandidate) {
        if name == nil { name = other.name }
        if other.avatarURL != nil && (avatarURL == nil || avatarURL == Self.avatarURL(for: login)) { avatarURL = other.avatarURL }
    }
}

enum ReviewerSuggestions {
    /// The lists in priority order, each login once at its first place, minus excluded logins and bots.
    /// Search hits already match the query; the suggestions are filtered by it here.
    static func merge(_ lists: [[ReviewerCandidate]], excluding: Set<String>, query: String = "") -> [ReviewerCandidate] {
        let excluded = Set(excluding.map { $0.lowercased() })
        var merged: [ReviewerCandidate] = []
        var positions: [String: Int] = [:]
        for candidate in lists.joined() {
            guard !excluded.contains(candidate.id), !GitHubActor.isBot(login: candidate.login, typename: nil) else { continue }
            guard candidate.source == .search || matches(candidate, query: query) else { continue }
            if let position = positions[candidate.id] {
                merged[position].fill(from: candidate)
            } else {
                positions[candidate.id] = merged.count
                merged.append(candidate)
            }
        }
        return merged
    }

    static func matches(_ candidate: ReviewerCandidate, query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return true }
        return candidate.login.localizedCaseInsensitiveContains(query) || candidate.name?.localizedCaseInsensitiveContains(query) == true
    }
}

/// A reviewer as the inspector lists them.
struct ReviewerEntry: Hashable, Identifiable {
    enum Status: Hashable {
        case requested
        case reviewed(String)   // the latest review's state: APPROVED, CHANGES_REQUESTED, COMMENTED, DISMISSED
        case held               // chosen for a trial or draft, requested when it is published
    }

    var actor: GitHubActor
    var status: Status
    var isPending = false       // a change sent to GitHub and not yet confirmed

    var id: String { actor.login.lowercased() }
    var isTeam: Bool { actor.login.contains("/") }
    var canRemove: Bool { !isPending && (status == .requested || status == .held) }

    var canRerequest: Bool {
        guard !isPending, !actor.isBot, !isTeam, case .reviewed = status else { return false }
        return true
    }

    static func placeholder(_ login: String) -> GitHubActor {
        GitHubActor(login: login, isBot: false, avatarURL: ReviewerCandidate.avatarURL(for: login))
    }
}

/// A reviewer change sent to GitHub, shown before the refreshed conversation confirms it.
enum ReviewerChange: Hashable, Sendable {
    case add(GitHubActor)
    case remove(String)
    case rerequest(String)

    var isAdd: Bool {
        if case .add = self { return true }
        return false
    }

    var login: String {
        switch self {
        case .add(let actor): actor.login
        case .remove(let login), .rerequest(let login): login
        }
    }

    var verb: String {
        switch self {
        case .add: "request a review from"
        case .remove: "remove the review request for"
        case .rerequest: "re-request a review from"
        }
    }
}

enum ReviewerRoster {
    /// GitHub's reviewers, then the held picks it doesn't list yet, with the in-flight changes applied on top.
    static func entries(github: [ReviewerVerdict], held: [String], changes: [ReviewerChange]) -> [ReviewerEntry] {
        var entries = github.map { verdict in
            ReviewerEntry(actor: verdict.reviewer, status: verdict.verdict == "REQUESTED" ? .requested : .reviewed(verdict.verdict))
        }
        for login in held where !entries.contains(where: { $0.id == login.lowercased() }) {
            entries.append(ReviewerEntry(actor: ReviewerEntry.placeholder(login), status: .held))
        }
        for change in changes {
            let index = entries.firstIndex { $0.id == change.login.lowercased() }
            switch change {
            case .add(let actor):
                if let index {
                    entries[index].status = .requested
                    entries[index].isPending = true
                } else {
                    entries.append(ReviewerEntry(actor: actor, status: .requested, isPending: true))
                }
            case .remove:
                if let index { entries.remove(at: index) }
            case .rerequest:
                if let index {
                    entries[index].status = .requested
                    entries[index].isPending = true
                }
            }
        }
        return entries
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

    /// The repo whose people can be asked, for search; nil for a trial with no GitHub origin.
    static func repo(of context: ReviewContext) -> String? {
        if let pullRequest = context.pullRequest { return pullRequest.repo }
        guard let trial = context.trial else { return nil }
        return trial.draftPRRepo ?? RepoLocator.originSlug(ofCheckout: trial.repoPath)
    }
}

/// One review's reviewers: picks held for publishing, changes in flight, and the suggestions for the picker.
@MainActor
@Observable
final class ReviewersModel {
    /// Debug runs print the `gh` commands that would change reviewers instead of running them.
    static var dryRun = false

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
    /// Runs a `gh` command; tests replace it.
    @ObservationIgnored var runCommand: @Sendable ([String]) async throws -> Void = { _ = try await Shell.run($0) }
    @ObservationIgnored private var suggestionsLoaded = false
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
            held = record.reviewers ?? []
            claude = (record.suggestedReviewers ?? []).map(ReviewerCandidate.init(claude:))
        } else if let pullRequest = context.pullRequest {
            held = PullRequestState.load(repo: pullRequest.repo, number: pullRequest.number).reviewers ?? []
        }
    }

    func entries(conversation: PRConversation?, destination: ReviewerDestination?) -> [ReviewerEntry] {
        ReviewerRoster.entries(
            github: conversation?.reviewers ?? [], held: destination?.holdsReviewers == true ? held : [], changes: changes)
    }

    /// Who the picker leaves out: the author, the user, and everyone already listed.
    func excluded(_ entries: [ReviewerEntry], conversation: PRConversation?) -> Set<String> {
        var logins = Set(entries.map(\.id))
        for login in [viewer, author, conversation?.viewer, conversation?.author?.login] {
            if let login, !login.isEmpty { logins.insert(login.lowercased()) }
        }
        return logins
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
        await GitHubWork.$surface.withValue(.reviewers) { await fetchSuggestions(ref: ref, files: files) }
        WaitTracker.shared.record(.reviewers, subject, startedAt: started, outcome: .loaded, source: nil)
    }

    private func fetchSuggestions(ref: PullRequestRef?, files: [DiffFile]) async {
        isLoadingSuggestions = true
        defer {
            isLoadingSuggestions = false
            suggestionsLoaded = !claude.isEmpty || !github.isEmpty || !maintainers.isEmpty
        }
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
            NSLog("LGTM: reviewer suggestions failed: \(GitHubClient.describe(error))")
        }
        guard claude.isEmpty, let repo, !changed.isEmpty else { return }
        let excluded = Set([viewer, author].compactMap(\.self))
        maintainers = await ReviewerClient.maintainers(repo: repo, files: changed, excluding: excluded)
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
            try await Self.perform(batch, on: ref, dryRun: Self.dryRun, run: runCommand)
        } catch {
            settle(batch)
            let logins = batch.map(\.login).formatted(.list(type: .and))
            errorMessage = "Couldn't \(change.verb) \(logins): \(GitHubClient.describe(error))"
            return
        }
        guard !Self.dryRun else { return }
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
            print("dry run: \(Shell.displayLine(args))")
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
            errorMessage = String(describing: error)
        }
    }
}

/// Search results per repo and query, shared by every review; owners that aren't organizations are remembered.
@MainActor
final class ReviewerDirectory {
    static let shared = ReviewerDirectory()

    private var results: [String: [ReviewerCandidate]] = [:]
    private var orgsWithoutTeams: Set<String> = []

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
                NSLog("LGTM: team search in \(org) failed: \(GitHubClient.describe(error))")
                return await users ?? []
            }
        }
        guard let users = await users else { return teams }
        results[key] = users + teams
        return users + teams
    }
}
