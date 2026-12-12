import Foundation
import notify

/// Darwin notifications between the `lgtm` CLI, which writes the database, and the app, which reloads from it.
public enum ChangeNotice {
    public static func post(_ name: String) {
        notify_post(name)
    }
}

/// Calls `handler` on `queue` each time `name` is posted, from any process, until it is deallocated.
public final class ChangeListener: @unchecked Sendable {
    private var token: Int32 = 0

    public init?(name: String, queue: DispatchQueue = .main, handler: @escaping @Sendable () -> Void) {
        let status = notify_register_dispatch(name, &token, queue) { _ in handler() }
        guard status == NOTIFY_STATUS_OK else { return nil }
    }

    deinit {
        notify_cancel(token)
    }
}
