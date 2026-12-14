import SwiftUI

/// Times what views wait on GitHub for. Views showing the same data share one record, kept while any still shows.
@MainActor
final class WaitTracker {
    static let shared = WaitTracker()

    private struct Key: Hashable {
        var surface: GitHubSurface
        var subject: String
    }

    private struct Need {
        var startedAt: Date
        var source: GitHubWork.Purpose?
        var views = 1
        var settled: Bool
    }

    private var needs: [Key: Need] = [:]
    /// Debug runs and tests leave it off, so they never write into the user's numbers.
    var isEnabled = false
    private let db: Database

    init(db: Database = .shared) {
        self.db = db
    }

    /// A view needs the data: one already there, or already failed, is recorded at once; a missing one starts a wait.
    func began(
        _ surface: GitHubSurface, _ subject: String, ready: Bool, failed: Bool, loading: GitHubWork.Purpose?,
        loadedBy: GitHubWork.Purpose?
    ) {
        let key = Key(surface: surface, subject: subject)
        if needs[key] != nil {
            needs[key]?.views += 1
            return
        }
        needs[key] = Need(startedAt: .now, source: ready ? loadedBy : loading, settled: ready || failed)
        if ready {
            write(key, outcome: .ready, seconds: 0, source: loadedBy)
        } else if failed {
            write(key, outcome: .failed, seconds: 0, source: nil)
        }
    }

    /// The data arrived, or its load failed.
    func settled(_ surface: GitHubSurface, _ subject: String, failed: Bool) {
        let key = Key(surface: surface, subject: subject)
        guard let need = needs[key], !need.settled else { return }
        needs[key]?.settled = true
        write(key, outcome: failed ? .failed : .loaded, seconds: Date.now.timeIntervalSince(need.startedAt), source: need.source)
    }

    /// A view stopped showing it; the last one to go records a wait still open as left.
    func ended(_ surface: GitHubSurface, _ subject: String) {
        let key = Key(surface: surface, subject: subject)
        guard let need = needs[key] else { return }
        guard need.views <= 1 else {
            needs[key]?.views -= 1
            return
        }
        needs[key] = nil
        if !need.settled { write(key, outcome: .left, seconds: Date.now.timeIntervalSince(need.startedAt), source: need.source) }
    }

    /// For loads that aren't tied to a view's lifetime, e.g. a picker's suggestions.
    func record(_ surface: GitHubSurface, _ subject: String, startedAt: Date, outcome: WaitOutcome, source: GitHubWork.Purpose?) {
        let seconds = outcome == .ready ? 0 : Date.now.timeIntervalSince(startedAt)
        write(Key(surface: surface, subject: subject), outcome: outcome, seconds: seconds, source: source, startedAt: startedAt)
    }

    private func write(
        _ key: Key, outcome: WaitOutcome, seconds: Double, source: GitHubWork.Purpose?, startedAt: Date? = nil
    ) {
        guard isEnabled else { return }
        let wait = WaitRecord(
            surface: key.surface, subject: key.subject, startedAt: startedAt ?? needs[key]?.startedAt ?? .now,
            seconds: seconds, outcome: outcome, source: source)
        try? Telemetry.record(wait, in: db)
    }
}

/// Records how long this view waits for `subject`'s data while it shows; a nil subject means it needs none.
private struct WaitTelemetryModifier: ViewModifier {
    let surface: GitHubSurface
    let subject: String?
    let ready: Bool
    let failed: Bool
    let loading: GitHubWork.Purpose?
    let loadedBy: GitHubWork.Purpose?

    func body(content: Content) -> some View {
        content
            .onAppear { begin(subject) }
            .onChange(of: subject) { old, new in
                if let old { WaitTracker.shared.ended(surface, old) }
                begin(new)
            }
            .onChange(of: ready || failed) { _, settled in
                if settled, let subject { WaitTracker.shared.settled(surface, subject, failed: !ready) }
            }
            .onDisappear { if let subject { WaitTracker.shared.ended(surface, subject) } }
    }

    private func begin(_ subject: String?) {
        guard let subject else { return }
        WaitTracker.shared.began(surface, subject, ready: ready, failed: failed, loading: loading, loadedBy: loadedBy)
    }
}

extension PullRequestRef {
    /// How waits name a PR or an issue: "owner/name#n".
    var waitSubject: String { "\(repo)#\(number)" }
}

extension View {
    /// `loading` is who is fetching the data now, `loadedBy` who fetched the copy shown.
    func waitTelemetry(
        _ surface: GitHubSurface, subject: String?, ready: Bool, failed: Bool = false, loading: GitHubWork.Purpose? = nil,
        loadedBy: GitHubWork.Purpose? = nil
    ) -> some View {
        modifier(
            WaitTelemetryModifier(
                surface: surface, subject: subject, ready: ready, failed: failed, loading: loading, loadedBy: loadedBy))
    }
}
