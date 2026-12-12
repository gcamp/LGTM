import Foundation

/// Reloads the stores the `lgtm` CLI writes to (trials, projects, replies) each time a write posts
/// `Database.changeNotification`, from the CLI or from the app itself.
@MainActor
final class StoreChangeObserver {
    private let reloads: [@MainActor () -> Void]
    private var listener: ChangeListener?

    init(reloads: [@MainActor () -> Void]) {
        self.reloads = reloads
    }

    func start(name: String = Database.changeNotification) {
        guard listener == nil else { return }
        listener = ChangeListener(name: name) { [weak self] in
            MainActor.assumeIsolated { self?.changed() }
        }
    }

    func changed() {
        for reload in reloads { reload() }
    }
}
