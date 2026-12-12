import Foundation

/// The project a quick action's PR or trial belongs to, and where its session is recorded.
@MainActor
protocol ProjectLookup: AnyObject {
    /// `key` is "owner/name#n", lowercased like `RemotePR.draftKey`.
    func project(forPullRequest key: String) -> Project?
    func project(for trial: LocalTrial) -> Project?
    func notesURL(for id: ProjectID) -> URL
    /// Appends `sessionId` to the project's `sessionIds` unless it is already there.
    func addSession(_ sessionId: String, to id: ProjectID)
}

extension ProjectStore: ProjectLookup {}
