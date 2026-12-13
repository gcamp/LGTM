/// Runs only the latest scheduled work, once nothing new is scheduled for `delay`.
@MainActor
final class Debouncer {
    private let delay: Duration
    private var task: Task<Void, Never>?

    init(delay: Duration = .milliseconds(150)) {
        self.delay = delay
    }

    /// `after` overrides the delay, e.g. zero to run at once while still replacing pending work.
    func schedule(after delay: Duration? = nil, _ work: @escaping @MainActor () async -> Void) {
        task?.cancel()
        task = Task { [delay = delay ?? self.delay] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await work()
        }
    }
}
