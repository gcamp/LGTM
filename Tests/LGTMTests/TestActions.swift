import Foundation
@testable import LGTMApp

extension ReviewActions {
    /// As the app has it, without reading GitHub after a publish.
    static func offline(_ hub: ReviewHub, _ quickActions: QuickActionRunner) -> ReviewActions {
        ReviewActions(hub: hub, quickActions: quickActions, refresh: {})
    }
}
