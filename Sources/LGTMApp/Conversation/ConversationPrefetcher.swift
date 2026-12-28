import Foundation

/// Fetches conversations before the user opens them, a few at a time and each once per update.
@MainActor
final class ConversationPrefetcher {
    struct Request {
        struct Key: Hashable {
            var ref: PullRequestRef
            var updatedAt: Date?
            var status: PRStatus?
        }

        /// The PR or issue and when it last moved, so it is fetched again only once it moves.
        var key: Key
        var isCurrent: Bool
        var load: @MainActor () async -> Void

        init(
            _ ref: PullRequestRef, updatedAt: Date?, status: PRStatus? = nil, isCurrent: Bool, load: @escaping @MainActor () async -> Void
        ) {
            key = Key(ref: ref, updatedAt: updatedAt, status: status)
            self.isCurrent = isCurrent
            self.load = load
        }
    }

    static let concurrency = 3
    private var queue: [Request] = []
    private var started: Set<Request.Key> = []
    private var running = 0

    /// Replaces what is waiting; the first ones are fetched first.
    func prefetch(_ requests: [Request]) {
        started.formIntersection(requests.map(\.key))
        queue = requests.filter { !$0.isCurrent && !started.contains($0.key) }
        pump()
    }

    private func pump() {
        while running < Self.concurrency, !queue.isEmpty {
            let request = queue.removeFirst()
            guard started.insert(request.key).inserted else { continue }
            running += 1
            Task {
                await GitHubWork.$purpose.withValue(.prefetch) { await request.load() }
                running -= 1
                pump()
            }
        }
    }
}
