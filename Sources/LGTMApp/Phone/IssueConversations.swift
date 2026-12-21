import Foundation

/// The conversations of the inbox issues the phone reads, shared by the publisher and the phone's actions on them.
@MainActor
final class IssueConversations {
    private var models: [PullRequestRef: ConversationModel] = [:]

    func model(for ref: PullRequestRef) -> ConversationModel {
        if let model = models[ref] { return model }
        let model = ConversationModel()
        models[ref] = model
        return model
    }

    /// Forgets the issues no longer published.
    func keep(_ refs: Set<PullRequestRef>) {
        models = models.filter { refs.contains($0.key) }
    }
}
