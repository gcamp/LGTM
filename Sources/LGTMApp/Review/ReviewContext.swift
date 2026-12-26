import Foundation

/// GitHub-side facts about a PR under review.
struct PullRequestInfo: Codable, Hashable, Sendable {
    var repo: String            // "owner/name"
    var number: Int
    var url: URL
    var headRefName: String
    var headRefOid: String
    var baseRefName: String
    var isDraft: Bool

    var ref: PullRequestRef { PullRequestRef(repo: repo, number: number) }
}

/// Everything needed to diff, review, deliver and publish one target, resolved from the registry or GitHub.
struct ReviewContext: Hashable, Sendable {
    var target: ReviewTarget
    var title: String
    var body: String
    var branch: String              // local branch for a trial, head ref for a PR
    var baseRef: String             // what the diff is taken against, e.g. "origin/main"
    var repoPath: String?           // main checkout; nil for a PR with no local clone
    var workingDirectory: String?   // where git runs and where Claude works (worktree, else checkout)
    var sessionId: String?
    var reviewedHead: String?
    var pullRequest: PullRequestInfo?
    var trial: LocalTrial?
    var projectId: ProjectID? = nil
    var projectName: String? = nil
    /// The T3 thread that wrote the branch, or the one its last review went to; reviews go there.
    var threadId: String? = nil

    /// For the user only: the trial's notes, which its PR keeps.
    var notes: String? = nil

    var baseBranch: String { Publishing.baseBranch(baseRef) }

    static func resolve(_ target: ReviewTarget) async throws -> ReviewContext {
        switch target {
        case .trial(let id):
            guard let trial = TrialStore.record(id) else { throw ReviewError.missingTrial(id) }
            return forTrial(trial)
        case .pullRequest(let ref):
            return try await forPullRequest(ref)
        }
    }

    /// `projects` saves reading them again for each of many trials.
    static func forTrial(_ trial: LocalTrial, projects: [Project] = ProjectStore.loadProjects()) -> ReviewContext {
        let worktreeExists = FileManager.default.fileExists(atPath: trial.worktreePath)
        let project = ProjectMembership.project(for: trial, in: projects)
        return ReviewContext(
            target: .trial(trial.id), title: trial.title, body: trial.body, branch: trial.branch,
            baseRef: trial.baseRef, repoPath: trial.repoPath,
            workingDirectory: worktreeExists ? trial.worktreePath : trial.repoPath,
            sessionId: trial.sessionId, reviewedHead: trial.reviewedHead, pullRequest: nil, trial: trial,
            projectId: project?.id, projectName: project?.name, threadId: trial.threadId, notes: trial.notes)
    }

    private static func forPullRequest(_ ref: PullRequestRef) async throws -> ReviewContext {
        let (repo, number) = (ref.repo, ref.number)
        let json = try await Shell.run([
            "gh", "pr", "view", "\(number)", "-R", repo,
            "--json", "title,body,url,headRefName,headRefOid,baseRefName,isDraft",
        ])
        let view = try JSONDecoder().decode(PullRequestView.self, from: Data(json.utf8))
        let info = PullRequestInfo(
            repo: repo, number: number, url: view.url, headRefName: view.headRefName, headRefOid: view.headRefOid,
            baseRefName: view.baseRefName, isDraft: view.isDraft)
        let state = PullRequestState.load(repo: repo, number: number)
        let clone = RepoLocator.clone(of: repo)
        let origin = await T3Origin.find(ref, branch: view.headRefName, state: state)
        let session = origin.session
        let sessionDirectory = session?.cwd.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
        let project = ProjectMembership.project(forPullRequest: ref.key, creator: session?.sessionId, in: ProjectStore.loadProjects())
        return ReviewContext(
            target: .pullRequest(ref), title: state.title ?? view.title,
            body: state.body ?? view.body, branch: view.headRefName, baseRef: "origin/\(view.baseRefName)",
            repoPath: clone, workingDirectory: sessionDirectory ?? clone, sessionId: session?.sessionId,
            reviewedHead: state.reviewedHead, pullRequest: info, trial: nil, projectId: project?.id, projectName: project?.name,
            threadId: origin.threadId, notes: state.notes)
    }

    private struct PullRequestView: Decodable {
        var title: String
        var body: String
        var url: URL
        var headRefName: String
        var headRefOid: String
        var baseRefName: String
        var isDraft: Bool
    }
}

enum ReviewError: LocalizedError {
    case missingTrial(TrialID)
    case nothingToSend
    case noSession

    var errorDescription: String? {
        switch self {
        case .missingTrial(let id): "No trial \(id) is registered."
        case .nothingToSend: "Add a comment or an overall note before sending."
        case .noSession: "No Claude session is known for this branch."
        }
    }
}
