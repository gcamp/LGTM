import Foundation
import Observation

/// Single source of truth the menu and windows observe.
@MainActor
@Observable
final class AppStore {
    var localTrials: [LocalTrial] = []
    var remotePRs: [RemotePR] = []
    var lastError: String?
    @ObservationIgnored let tipWatcher = BranchTipWatcher()
    @ObservationIgnored let replyStore = ReplyStore()
    @ObservationIgnored let runTracker = BackgroundRunTracker()
    @ObservationIgnored let quickActions = QuickActionRunner()

    /// GitHub drafts the user reviews locally, minus those a local trial already mirrors.
    var draftsToReview: [RemotePR] {
        let mirrored = Set(localTrials.compactMap(\.draftKey))
        return remotePRs.filter { $0.section == .draft && !mirrored.contains($0.draftKey) }
    }

    /// Everything under "To review" plus PRs that need the user (CI failing, changes requested, ready to merge).
    var attentionCount: Int {
        localTrials.count + draftsToReview.count + remotePRs.filter(\.needsAttention).count
    }
}
