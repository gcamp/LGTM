import Foundation
import Testing
@testable import LGTMApp
import LGTMCore

struct SnoozeTests {
    static let toronto: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Toronto")!
        calendar.locale = Locale(identifier: "en_US")
        return calendar
    }()

    static func date(_ iso: String) -> Date {
        ISO8601DateFormatter().date(from: iso)!
    }

    static func wake(_ preset: SnoozePreset, from iso: String) -> Date {
        preset.date(from: date(iso), calendar: toronto)
    }

    /// ICU puts a narrow no-break space before AM/PM.
    static func plain(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{202F}", with: " ")
    }

    // MARK: - Presets

    @Test func tomorrowIsNineInTheMorningAcrossDST() {
        // Saturday evening before spring forward: Sunday 9 AM is EDT.
        #expect(Self.wake(.tomorrow, from: "2026-03-07T22:00:00-05:00") == Self.date("2026-03-08T09:00:00-04:00"))
        // Saturday evening before fall back: Sunday 9 AM is EST.
        #expect(Self.wake(.tomorrow, from: "2026-10-31T20:00:00-04:00") == Self.date("2026-11-01T09:00:00-05:00"))
        // Just after midnight it is still the next calendar day.
        #expect(Self.wake(.tomorrow, from: "2026-12-11T00:10:00-05:00") == Self.date("2026-12-12T09:00:00-05:00"))
    }

    @Test func laterTodayIsThreeElapsedHours() {
        let now = Self.date("2026-03-08T00:30:00-05:00")
        let wake = SnoozePreset.laterToday.date(from: now, calendar: Self.toronto)
        #expect(wake.timeIntervalSince(now) == 3 * 3600)
        #expect(Self.toronto.component(.hour, from: wake) == 4)
        #expect(SnoozePreset.laterToday.title(from: now, calendar: Self.toronto) == "Later Today")
        #expect(SnoozePreset.laterToday.title(from: Self.date("2026-12-11T22:00:00-05:00"), calendar: Self.toronto) == "In 3 Hours")
    }

    @Test func mondayIsTheNextMonday() {
        #expect(Self.wake(.monday, from: "2026-12-11T15:00:00-05:00") == Self.date("2026-12-14T09:00:00-05:00"))
        #expect(Self.wake(.monday, from: "2026-12-13T23:30:00-05:00") == Self.date("2026-12-14T09:00:00-05:00"))
        // On a Monday, even before 9 AM, it is the following Monday.
        #expect(Self.wake(.monday, from: "2026-12-14T08:00:00-05:00") == Self.date("2026-12-21T09:00:00-05:00"))
        #expect(Self.wake(.monday, from: "2026-12-14T18:00:00-05:00") == Self.date("2026-12-21T09:00:00-05:00"))
        // Over the spring-forward weekend.
        #expect(Self.wake(.monday, from: "2026-03-06T12:00:00-05:00") == Self.date("2026-03-09T09:00:00-04:00"))
    }

    @Test func nextWeekKeepsTheWallClockTime() {
        #expect(Self.wake(.nextWeek, from: "2026-03-05T10:00:00-05:00") == Self.date("2026-03-12T10:00:00-04:00"))
        #expect(Self.wake(.nextWeek, from: "2026-10-29T10:00:00-04:00") == Self.date("2026-11-05T10:00:00-05:00"))
    }

    // MARK: - Blocker references

    @Test func parsesBlockerReferences() {
        let own = "Acme/lgtm"
        #expect(PullRequestRef.parse("Acme/infra#3631", defaultRepo: own) == PullRequestRef(repo: "Acme/infra", number: 3631))
        #expect(PullRequestRef.parse(" infra#3631 ", defaultRepo: own) == PullRequestRef(repo: "Acme/infra", number: 3631))
        #expect(PullRequestRef.parse("#12", defaultRepo: own) == PullRequestRef(repo: "Acme/lgtm", number: 12))
        #expect(PullRequestRef.parse("https://github.com/Acme/infra/pull/3631/files?w=1#diff", defaultRepo: nil)
            == PullRequestRef(repo: "Acme/infra", number: 3631))
        #expect(PullRequestRef.parse("github.com/o/r/pull/1", defaultRepo: nil) == nil)
        #expect(PullRequestRef.parse("https://github.com/o/r/issues/5", defaultRepo: nil) == nil)
        #expect(PullRequestRef.parse("infra#3631", defaultRepo: nil) == nil)
        #expect(PullRequestRef.parse("#5", defaultRepo: nil) == nil)
        #expect(PullRequestRef.parse("infra#abc", defaultRepo: own) == nil)
        #expect(PullRequestRef.parse("infra#0", defaultRepo: own) == nil)
        #expect(PullRequestRef.parse("a b/c#1", defaultRepo: nil) == nil)
        #expect(PullRequestRef.parse("o/r\") { x }#1", defaultRepo: nil) == nil)
        #expect(PullRequestRef.parse("o/r/x#1", defaultRepo: nil) == nil)
        #expect(PullRequestRef(repo: "Acme/infra", number: 3631).label == "infra#3631")
    }

    @Test func batchesBlockerLookups() {
        let query = BlockerLookup.query(count: 2)
        #expect(query.hasPrefix("query($o0: String!, $n0: String!, $p0: Int!, $o1: String!"))
        #expect(query.contains("b1: repository(owner: $o1, name: $n1) { pullRequest(number: $p1) { state } }"))
    }

    // MARK: - Wake rules

    @Test func wakesAtItsTimeOrWhenTheBlockerCloses() {
        let now = Self.date("2026-12-11T12:00:00-05:00")
        let blocker = PullRequestRef(repo: "o/infra", number: 3)
        var woke = SnoozeRecord(wake: .until(now.addingTimeInterval(-60)), note: nil, at: now, pr: nil)
        woke.wokeAt = now
        let records = [
            "o/r#1": SnoozeRecord(wake: .until(now.addingTimeInterval(-1)), note: nil, at: now, pr: nil),
            "o/r#2": SnoozeRecord(wake: .until(now.addingTimeInterval(3600)), note: nil, at: now, pr: nil),
            "o/r#3": SnoozeRecord(wake: .merged([blocker]), note: nil, at: now, pr: nil),
            "o/r#5": SnoozeRecord(wake: .merged([blocker, PullRequestRef(repo: "o/infra", number: 4)]), note: nil, at: now, pr: nil),
            "trial-a": SnoozeRecord(wake: .until(now), note: nil, at: now, pr: nil),
            "o/r#4": woke,
        ]
        #expect(SnoozedItems.dueKeys(records, at: now) == ["o/r#1", "trial-a"])
        #expect(SnoozedItems.dueKeys(records, at: now, closedBlockers: [blocker]) == ["o/r#1", "o/r#3", "trial-a"])
        // Several blockers wake it only once every one has closed.
        let both: Set = [blocker, PullRequestRef(repo: "O/Infra", number: 4)]
        #expect(SnoozedItems.dueKeys(records, at: now, closedBlockers: both) == ["o/r#1", "o/r#3", "o/r#5", "trial-a"])
        #expect(SnoozedItems.nextWake(records) == now.addingTimeInterval(-1))
    }

    @Test func activityShowsButNeverWakes() {
        let now = Self.date("2026-12-11T12:00:00-05:00")
        var pr = Self.pr(updatedAt: now)
        var record = SnoozeRecord(wake: .until(now.addingTimeInterval(3600)), note: "waiting on Juan's deploy", at: now, pr: pr)
        #expect(!record.hasActivity(pr))
        pr.updatedAt = now.addingTimeInterval(60)
        #expect(record.hasActivity(pr))
        record.markSeen(pr)
        #expect(!record.hasActivity(pr))
        pr.checksFailed = true
        #expect(record.hasActivity(pr))
        #expect(SnoozedItems.dueKeys(["o/r#1": record], at: now) == [])
    }

    @Test func noteIsTrimmedAndBlankDropped() {
        let now = Date.now
        #expect(SnoozeRecord(wake: .until(now), note: "  wait  ", at: now, pr: nil).note == "wait")
        #expect(SnoozeRecord(wake: .until(now), note: "   ", at: now, pr: nil).note == nil)
    }

    // MARK: - Persistence

    @Test func roundTripsThroughTheDatabase() throws {
        let now = Self.date("2026-12-11T12:00:00Z")
        var records = [
            "Acme/lgtm#7": SnoozeRecord(wake: .merged([PullRequestRef(repo: "Acme/infra", number: 3631), PullRequestRef(repo: "Acme/lgtm", number: 9)]),
                                             note: "waiting on Juan's deploy", at: now, pr: Self.pr(updatedAt: now)),
            "trial-a": SnoozeRecord(wake: .until(now.addingTimeInterval(3 * 3600)), note: nil, at: now, pr: nil),
        ]
        records["trial-a"]?.wokeAt = now
        records["trial-a"]?.seenChecksFailed = true
        records["trial-b"] = SnoozeRecord(wake: .trialMerged("actions-shared"), note: nil, at: now)
        let db = try TestDatabase.make()
        SnoozedItems.save(records.mapValues(Optional.some), in: db)
        #expect(SnoozedItems.load(in: db) == records)
        SnoozedItems.save(["trial-a": nil, "trial-b": nil], in: db)
        #expect(Array(SnoozedItems.load(in: db).keys) == ["Acme/lgtm#7"])
    }

    @Test func savesOnlyTheChangedRows() throws {
        let db = try TestDatabase.make()
        let record = SnoozeRecord(wake: .until(.distantFuture), note: nil, at: Self.date("2026-12-11T12:00:00Z"))
        SnoozedItems.save(["from-cli": record], in: db)
        SnoozedItems.save(["from-app": record], in: db)
        #expect(Set(SnoozedItems.load(in: db).keys) == ["from-cli", "from-app"])
    }

    @Test func aTrialBlockerWakesOnlyWhenTheTrialLeavesUnpublished() {
        let now = Self.date("2026-12-11T12:00:00-05:00")
        let records = ["trial-a": SnoozeRecord(wake: .trialMerged("shared"), note: nil, at: now)]
        #expect(SnoozedItems.dueKeys(records, at: now) == [])
        #expect(SnoozedItems.dueKeys(records, at: now, liveTrials: ["shared"]) == [])
        #expect(SnoozedItems.dueKeys(records, at: now, liveTrials: []) == ["trial-a"])
        #expect(SnoozeFormat.wakeLabel(records["trial-a"]!, now: now) == "until shared merges")
    }

    @Test func prunesClosedPRsAndGoneTrials() {
        let record = SnoozeRecord(wake: .until(.now), note: nil, at: .now, pr: nil)
        let records = ["o/r#1": record, "o/r#2": record, "trial-a": record, "trial-b": record, "bad#key#": record]
        #expect(Set(SnoozedItems.pruned(records, openPRs: ["o/r#1"], trials: nil).keys) == ["o/r#1", "trial-a", "trial-b"])
        #expect(Set(SnoozedItems.pruned(records, openPRs: nil, trials: ["trial-b"]).keys) == ["o/r#1", "o/r#2", "trial-b"])
    }

    @Test func keysRoundTrip() {
        let targets: [ReviewTarget] = [.pullRequest(PullRequestRef(repo: "Acme/infra", number: 3631)), .trial("fix-login-2026")]
        for target in targets { #expect(ReviewTarget(snoozeKey: target.snoozeKey) == target) }
        #expect(ReviewTarget(snoozeKey: "") == nil)
        let project = SnoozeSubject.project("bug-hunt")
        #expect(SnoozeSubject(key: project.key) == project && ReviewTarget(snoozeKey: project.key) == nil)
        for target in targets { #expect(SnoozeSubject(key: target.snoozeKey) == .review(target)) }
        #expect(targets[0].snoozeKey == "acme/infra#3631")
    }

    @Test func pullRequestsMatchWhateverTheRepoCasing() throws {
        let listed = PullRequestRef(repo: "Acme/Infra", number: 7)
        let typed = try #require(PullRequestRef.parse("acme/infra#7"))
        #expect(listed == typed && Set([listed, typed]).count == 1 && listed.key == typed.key)
        #expect(listed.description == "Acme/Infra#7" && listed != PullRequestRef(repo: "Acme/Infra", number: 8))
        #expect(ReviewTarget.pullRequest(listed) == ReviewTarget(snoozeKey: "ACME/infra#7"))
    }

    @Test func reviewTargetsDecodeTheStoredForm() throws {
        let stored = #"[{"pullRequest":{"repo":"O/R","number":1}},{"trial":{"_0":"t"}}]"#
        let targets = try JSONDecoder().decode([ReviewTarget].self, from: Data(stored.utf8))
        #expect(targets == [.pullRequest(PullRequestRef(repo: "O/R", number: 1)), .trial("t")])
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(String(decoding: try encoder.encode(targets), as: UTF8.self) == #"[{"pullRequest":{"number":1,"repo":"O\/R"}},{"trial":{"_0":"t"}}]"#)
    }

    // MARK: - Projects

    @MainActor @Test func aSnoozedProjectHoldsBackEveryReviewInIt() throws {
        let db = try TestDatabase.make()
        let store = AppStore(db: db)
        let projects = ProjectStore(store: store, db: db)
        let hub = ReviewHub(store: store)
        try ProjectRecords.save(Project(id: "p", name: "P", createdAt: .now, pullRequests: ["o/r#1"]), in: db)
        projects.reload()
        store.remotePRs = [Self.pr(updatedAt: .now, section: .ciFailing)]
        let target = store.remotePRs[0].target
        #expect(hub.badgeCount(inbox: .nothing, rows: .needsMe) == 1)

        let wake = Date.now.addingTimeInterval(3600)
        store.snooze([.project("p")], wake: .until(wake), note: "after launch")
        #expect(store.isSnoozed(target) && store.snooze(for: target) == nil && store.snoozedTargets == [target])
        #expect(hub.badgeCount(inbox: .nothing, rows: .needsMe) == 0 && store.attentionTargets.isEmpty)
        // One that joins later is held back too, and polling keeps the snooze.
        store.localTrials = [LocalTrial(
            id: "t", repoPath: "/r", worktreePath: "/r", branch: "b2", baseRef: "origin/main", title: "T", body: "", projectId: "p",
            createdAt: .now)]
        store.pruneSnoozes(openPRs: store.remotePRs, trials: store.localTrials)
        #expect(store.isSnoozed(.trial("t")) && AppStore(db: db).snoozedProjects == ["p"])

        #expect(store.wakeSnoozes(at: .now).isEmpty)
        #expect(store.wakeSnoozes(at: wake.addingTimeInterval(1)).mapValues(\.note) == ["project:p": "after launch"])
        #expect(!store.isSnoozed(target) && store.snoozes.isEmpty && SnoozedItems.load(in: db).isEmpty)
    }

    @MainActor @Test func archivingOrDeletingAProjectEndsItsSnooze() throws {
        let db = try TestDatabase.make()
        let store = AppStore(db: db)
        let projects = ProjectStore(store: store, db: db)
        for end in [{ projects.setArchived($0, true) }, { projects.delete($0) }] as [(ProjectID) -> Void] {
            let id = try #require(projects.create(name: "P"))
            store.snooze([.project(id)], wake: .until(.distantFuture), note: nil)
            #expect(store.snoozedProjects == [id])
            end(id)
            #expect(store.snoozes.isEmpty && SnoozedItems.load(in: db).isEmpty)
        }
    }

    // MARK: - Labels

    @Test func formatsWakeLabels() {
        let now = Self.date("2026-12-11T10:00:00-05:00")  // a Friday
        #expect(Self.label("2026-12-11T13:42:00-05:00", now: now) == "until 1:42 PM")
        #expect(Self.label("2026-12-12T09:00:00-05:00", now: now) == "until tomorrow 9 AM")
        #expect(Self.label("2026-12-14T09:00:00-05:00", now: now) == "until Mon 9 AM")
        #expect(Self.label("2026-12-18T10:00:00-05:00", now: now) == "until Dec 18")
        let blocked = SnoozeRecord(wake: .merged([PullRequestRef(repo: "o/infra", number: 3631)]), note: nil, at: now, pr: nil)
        #expect(SnoozeFormat.wakeLabel(blocked, now: now) == "until infra#3631 merges")
        let two = SnoozeRecord(wake: .merged(PullRequestRef.parseList("o/infra#1, o/web#2") ?? []), note: nil, at: now, pr: nil)
        #expect(SnoozeFormat.wakeLabel(two, now: now) == "until infra#1 and web#2 merge")
        let three = SnoozeRecord(wake: .merged(PullRequestRef.parseList("o/a#1 o/b#2 o/c#3") ?? []), note: nil, at: now, pr: nil)
        #expect(SnoozeFormat.wakeLabel(three, now: now) == "until 3 PRs merge")
        let header = SnoozeFormat.headerParts(three, now: now)
        #expect(header.map(\.text).joined() == "Snoozed until a#1, b#2 and c#3 merge")
        #expect(header.compactMap(\.url) == ["https://github.com/o/a/pull/1", "https://github.com/o/b/pull/2", "https://github.com/o/c/pull/3"])
        #expect(PullRequestRef.parseList("o/a#1, nope") == nil && PullRequestRef.parseList(" , ") == nil)
        #expect(Self.plain(SnoozeFormat.detail(Self.date("2026-12-18T10:00:00-05:00"), now: now, calendar: Self.toronto))
            == "Fri, Dec 18 at 10 AM")
    }

    static func label(_ iso: String, now: Date) -> String {
        let record = SnoozeRecord(wake: .until(date(iso)), note: nil, at: now, pr: nil)
        return plain(SnoozeFormat.wakeLabel(record, now: now, calendar: toronto))
    }

    static func pr(updatedAt: Date, section: PRSection = .awaitingReview) -> RemotePR {
        RemotePR(
            repo: "o/r", number: 1, title: "PR", url: URL(string: "https://github.com/o/r/pull/1")!, headRef: "b",
            isDraft: false, section: section, updatedAt: updatedAt)
    }
}
