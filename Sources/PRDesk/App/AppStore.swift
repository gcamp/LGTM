import Foundation
import Observation

/// Single source of truth the menu and windows observe.
@MainActor
@Observable
final class AppStore {
    var localTrials: [LocalTrial] = []
    var remotePRs: [RemotePR] = []
    var lastError: String?

    /// Local trials awaiting review plus PRs that need the user (CI failing, changes requested, ready to merge).
    var attentionCount: Int {
        localTrials.count + remotePRs.filter { $0.section.needsAttention }.count
    }
}
