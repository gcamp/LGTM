import Foundation
import Testing
@testable import LGTMApp
@testable import LGTMCore

struct TelemetryTests {
    private let start = TestDatabase.date

    private func wait(
        _ surface: GitHubSurface, _ seconds: Double, _ outcome: WaitOutcome, source: GitHubWork.Purpose? = nil, at offset: Double = 0
    ) -> WaitRecord {
        WaitRecord(
            surface: surface, subject: "o/r#1", startedAt: start.addingTimeInterval(offset), seconds: seconds, outcome: outcome,
            source: source)
    }

    @Test func countsRequestsByHourSurfaceAndPurpose() throws {
        let db = try TestDatabase.make()
        for _ in 0..<3 { try Telemetry.countRequest(surface: .diff, purpose: .prefetch, at: start, in: db) }
        try Telemetry.countRequest(surface: .diff, purpose: .view, at: start.addingTimeInterval(7200), in: db)
        try Telemetry.countRequest(surface: .inbox, purpose: .poll, at: start, in: db)
        let counts = try Telemetry.requests(since: start, in: db)
        #expect(counts == [.diff: [.prefetch: 3, .view: 1], .inbox: [.poll: 1]])
        #expect(try Telemetry.requests(since: start.addingTimeInterval(7200), in: db) == [.diff: [.view: 1]])
    }

    @Test func recordsReadsAndPrunesWaits() throws {
        let db = try TestDatabase.make()
        let old = wait(.diff, 2, .loaded, at: -40 * 86_400)
        let recent = wait(.conversation, 1.5, .left, source: .prefetch)
        try Telemetry.record(old, in: db)
        try Telemetry.record(recent, in: db)
        try Telemetry.countRequest(surface: .diff, purpose: .view, at: old.startedAt, in: db)
        #expect(try Telemetry.waits(since: old.startedAt, in: db) == [old, recent])
        try Telemetry.prune(before: start.addingTimeInterval(-30 * 86_400), in: db)
        #expect(try Telemetry.waits(since: old.startedAt, in: db) == [recent])
        #expect(try Telemetry.requests(since: old.startedAt, in: db).isEmpty)
    }

    @Test func summarizesWaitsPerSurface() throws {
        let waits = [
            wait(.diff, 0, .ready, source: .prefetch),
            wait(.diff, 0, .ready, source: .view),
            wait(.diff, 1, .loaded),
            wait(.diff, 3, .loaded, source: .prefetch),
            wait(.diff, 0.5, .left),
            wait(.labels, 0.4, .failed),
        ]
        let summary = WaitSummary(
            waits: waits, requests: [.diff: [.prefetch: 9, .view: 2]], since: start, timeZone: TimeZone(identifier: "America/Toronto")!)
        #expect(summary.since == "2027-01-15T03:00:00-05:00")
        let diff = try #require(summary.surfaces.first { $0.surface == .diff })
        #expect(diff.needed == 5 && diff.ready == 2 && diff.readyFromPrefetch == 1)
        #expect(diff.waited == 2 && diff.waitedOnPrefetch == 1 && diff.left == 1 && diff.failed == 0)
        #expect(diff.readyPercent == 40)
        #expect(diff.waitSeconds.total == 4.5 && diff.waitSeconds.p50 == 1 && diff.waitSeconds.max == 3)
        #expect(diff.requests == ["prefetch": 9, "view": 2])
        #expect(summary.surfaces.map(\.surface) == [.diff, .labels])
        #expect(summary.slowest.map(\.seconds) == [3, 1, 0.5, 0.4])
    }

    @MainActor @Test func viewsSharingANeedRecordItOnce() throws {
        let db = try TestDatabase.make()
        let tracker = WaitTracker(db: db)
        tracker.isEnabled = true
        tracker.began(.conversation, "o/r#1", ready: false, failed: false, loading: .prefetch, loadedBy: nil)
        tracker.began(.conversation, "o/r#1", ready: false, failed: false, loading: nil, loadedBy: nil)
        tracker.settled(.conversation, "o/r#1", failed: false)
        tracker.settled(.conversation, "o/r#1", failed: false)
        tracker.ended(.conversation, "o/r#1")
        tracker.ended(.conversation, "o/r#1")
        tracker.began(.conversation, "o/r#1", ready: true, failed: false, loading: nil, loadedBy: .prefetch)
        tracker.ended(.conversation, "o/r#1")
        tracker.began(.diff, "o/r#1", ready: false, failed: false, loading: nil, loadedBy: nil)
        tracker.ended(.diff, "o/r#1")
        let waits = try Telemetry.waits(since: .distantPast, in: db)
        #expect(waits.map(\.outcome) == [.loaded, .ready, .left])
        #expect(waits.map(\.source) == [.prefetch, .prefetch, nil])
    }

    @Test func tagsGitHubCallsWithTheTaskLocals() async {
        let work = await GitHubWork.$purpose.withValue(.prefetch) {
            await GitHubWork.$surface.withValue(.diff) { (GitHubWork.surface, GitHubWork.purpose) }
        }
        #expect(work == (.diff, .prefetch))
        #expect((GitHubWork.surface, GitHubWork.purpose) == (.other, .view))
    }
}
