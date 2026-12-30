import Foundation
import Testing
@testable import LGTMCore

/// A database in a fresh temporary folder, which also holds its Projects notes.
enum TestDatabase {
    static func make(changeNotification: String? = nil) throws -> Database {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lgtm-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try Database(path: folder.appendingPathComponent("LGTM.sqlite").path, changeNotification: changeNotification)
    }

    static let date = Date(timeIntervalSince1970: 1_800_000_000)

    static func repoPaths(in db: Database) throws -> [String] {
        try db.query("SELECT repo FROM repo_paths ORDER BY repo").compactMap { $0.string("repo") }
    }

    /// A review row with sent comments `c1`… as the app saves it.
    static func addReview(_ key: String, commentIds: [String], in db: Database) throws {
        let comments = commentIds.map { #"{"id":"\#($0)","path":"a","startKey":"n1","endKey":"n1","lines":[],"text":"?","shortId":"\#($0)"}"# }
        try db.execute("INSERT INTO reviews (review_key, comments) VALUES (?, ?)", key, "[\(comments.joined(separator: ","))]")
    }
}

struct SchemaTests {
    @Test func testsStayOutOfTheRealDatabase() {
        #expect(!LGTMPaths.database.path.hasPrefix(URL.applicationSupportDirectory.path))
        #expect(!Database.shared.path.hasPrefix(URL.applicationSupportDirectory.path))
    }

    @Test func createsEveryTableAtTheLatestVersion() throws {
        let db = try TestDatabase.make()
        #expect(try db.userVersion == Schema.migrations.count)
        let tables = Set(try db.query("SELECT name FROM sqlite_master WHERE type = 'table'").compactMap { $0.string("name") })
        #expect(tables.isSuperset(of: [
            "trials", "projects", "project_members", "reviews", "replies", "pull_requests", "handled_reviews", "snoozes",
            "inbox_done", "quick_action_runs", "repo_paths", "dismissed_suggestions", "history", "my_turn_marks",
            "my_turn_verdicts", "publish_requests",
        ]))
        #expect(try db.query("PRAGMA journal_mode").first?.string("journal_mode") == "wal")
        #expect(try db.query("PRAGMA foreign_keys").first?.int("foreign_keys") == 1)
    }

    @Test func migratesAnEmptyFileOnceAndKeepsItsRows() throws {
        let db = try TestDatabase.make()
        try db.execute("INSERT INTO repo_paths (repo, path) VALUES ('o/r', '/r')")
        let reopened = try Database(path: db.path)
        #expect(try reopened.userVersion == Schema.migrations.count)
        #expect(try TestDatabase.repoPaths(in: reopened) == ["o/r"])
    }

    @Test func lowercasesPullRequestKeysKeepingTheNewestRow() throws {
        let db = try TestDatabase.make()
        try Self.rewindSnoozeBlockers(db)
        try db.executeScript("ALTER TABLE quick_action_runs DROP COLUMN verification; ALTER TABLE quick_action_runs DROP COLUMN also_targets; ALTER TABLE trials DROP COLUMN priority; ALTER TABLE trials DROP COLUMN notes; ALTER TABLE pull_requests DROP COLUMN notes; ALTER TABLE trials DROP COLUMN thread_id; ALTER TABLE pull_requests DROP COLUMN thread_id; ALTER TABLE pull_requests DROP COLUMN session_id; PRAGMA user_version = 4")
        for (key, snoozedAt) in [("O/R#1", 1.0), ("o/r#1", 2.0), ("Other/Repo#2", 1.0), ("Repo-Fix-Login", 1.0)] {
            try db.execute("INSERT INTO snoozes (item_key, snoozed_at, note) VALUES (?, ?, ?)", key, snoozedAt, key)
        }
        for (key, handledAt) in [("O/R#1", 3.0), ("o/r#1", 2.0), ("A/B#4", 1.0)] {
            try db.execute("INSERT INTO handled_reviews (pull_request, handled_at, head_oid) VALUES (?, ?, ?)", key, handledAt, key)
        }
        let migrated = try Database(path: db.path)
        let snoozes = try migrated.query("SELECT item_key, note FROM snoozes ORDER BY item_key")
        #expect(snoozes.map { [$0.string("item_key"), $0.string("note")] } == [
            ["Repo-Fix-Login", "Repo-Fix-Login"], ["o/r#1", "o/r#1"], ["other/repo#2", "Other/Repo#2"],
        ])
        let handled = try migrated.query("SELECT pull_request, head_oid FROM handled_reviews ORDER BY pull_request")
        #expect(handled.map { [$0.string("pull_request"), $0.string("head_oid")] } == [["a/b#4", "A/B#4"], ["o/r#1", "O/R#1"]])
    }

    @Test func movesASnoozesBlockerIntoItsList() throws {
        let db = try TestDatabase.make()
        try Self.rewindSnoozeBlockers(db)
        try db.executeScript("ALTER TABLE quick_action_runs DROP COLUMN verification; ALTER TABLE quick_action_runs DROP COLUMN also_targets; ALTER TABLE trials DROP COLUMN priority; ALTER TABLE trials DROP COLUMN notes; ALTER TABLE pull_requests DROP COLUMN notes; ALTER TABLE trials DROP COLUMN thread_id; ALTER TABLE pull_requests DROP COLUMN thread_id; ALTER TABLE pull_requests DROP COLUMN session_id; PRAGMA user_version = 6")
        try db.execute(
            "INSERT INTO snoozes (item_key, snoozed_at, blocker_repo, blocker_number) VALUES (?, ?, ?, ?)", "o/r#1", 1.0, "O/Infra", 12)
        try db.execute("INSERT INTO snoozes (item_key, snoozed_at) VALUES (?, ?)", "o/r#2", 1.0)
        let migrated = try Database(path: db.path)
        let records = try SnoozeRecords.all(in: migrated)
        #expect(records["o/r#1"]?.blockers == [PullRequestRef(repo: "O/Infra", number: 12)])
        #expect(records["o/r#2"]?.blockers == [])
    }

    /// Puts back the single-blocker columns migration 7 replaced, to replay it.
    static func rewindSnoozeBlockers(_ db: Database) throws {
        try db.executeScript("""
            ALTER TABLE snoozes ADD COLUMN blocker_repo TEXT;
            ALTER TABLE snoozes ADD COLUMN blocker_number INTEGER;
            ALTER TABLE snoozes DROP COLUMN blockers;
            """)
    }

    @Test func refusesADatabaseFromANewerBuild() throws {
        let db = try TestDatabase.make()
        try db.executeScript("PRAGMA user_version = \(Schema.migrations.count + 1)")
        #expect(throws: DatabaseError.self) { try Database(path: db.path) }
    }

    @Test func rollsBackAFailedTransaction() throws {
        let db = try TestDatabase.make()
        #expect(throws: DatabaseError.self) {
            try db.transaction {
                try db.execute("INSERT INTO repo_paths (repo, path) VALUES ('o/r', '/r')")
                try db.execute("INSERT INTO repo_paths (repo, path) VALUES ('o/r', '/again')")
            }
        }
        #expect(try TestDatabase.repoPaths(in: db).isEmpty)
    }

    // The app and the CLI each hold a connection: a writer waits on the busy timeout, a reader isn't blocked at all.
    @Test func twoConnectionsShareTheFileInWAL() async throws {
        let app = try TestDatabase.make()
        let cli = try Database(path: app.path)
        let (inserted, insertion) = AsyncStream<Void>.makeStream()
        let read = DispatchSemaphore(value: 0)
        async let writing: Void = BlockingThread.run(throwing: {
            defer { insertion.finish() }
            try app.transaction {
                try app.execute("INSERT INTO repo_paths (repo, path) VALUES ('a/a', '/a')")
                insertion.finish()
                _ = read.wait(timeout: .now() + 10)
                Thread.sleep(forTimeInterval: 0.4)
            }
        })
        for await _ in inserted {}
        #expect(try TestDatabase.repoPaths(in: cli).isEmpty)
        let started = Date.now
        read.signal()
        try cli.execute("INSERT INTO repo_paths (repo, path) VALUES ('b/b', '/b')")
        #expect(Date.now.timeIntervalSince(started) > 0.1)
        try await writing
        #expect(try TestDatabase.repoPaths(in: app) == ["a/a", "b/b"])
    }
}

struct TrialRecordTests {
    @Test func roundTripsEveryField() throws {
        let db = try TestDatabase.make()
        let project = try ProjectRecords.create(name: "P", in: db)
        let trial = LocalTrial(
            id: "repo-b", repoPath: "/r", worktreePath: "/r/wt", branch: "b", baseRef: "origin/main", title: "T", body: "B\nody",
            sessionId: "s", draftPRNumber: 4, draftPRRepo: "o/r", reviewedHead: "abc", projectId: project.id,
            createdAt: TestDatabase.date, reviewers: ["alice"], suggestedReviewers: [SuggestedReviewer(login: "bob", reason: "Owns it")],
            priority: .high)
        try TrialRecords.save(trial, in: db)
        #expect(try TrialRecords.record("repo-b", in: db) == trial)
        try TrialRecords.delete("repo-b", in: db)
        #expect(try TrialRecords.all(in: db).isEmpty)
    }

    @Test func reRegisteringKeepsTheUsersState() throws {
        let db = try TestDatabase.make()
        let registration = TrialRegistration(
            repoPath: "/Dev/repo", worktreePath: "/Dev/repo/wt", branch: "gcamp/fix it", baseRef: "origin/main", title: "First",
            body: "Body", sessionId: "s1", suggestedReviewers: [SuggestedReviewer(login: "bob")])
        var trial = try TrialRecords.register(registration, at: TestDatabase.date, in: db)
        #expect(trial.id == "repo-gcamp-fix-it")
        trial.reviewedHead = "abc"
        trial.reviewers = ["alice"]
        try TrialRecords.save(trial, in: db)

        var again = registration
        again.title = "Second"
        again.body = nil
        again.sessionId = nil
        let updated = try TrialRecords.register(again, at: TestDatabase.date.addingTimeInterval(60), in: db)
        #expect(updated.title == "Second" && updated.body == "Body" && updated.sessionId == "s1")
        #expect(updated.createdAt == TestDatabase.date && updated.reviewedHead == "abc" && updated.reviewers == ["alice"])
        #expect(try TrialRecords.all(in: db).count == 1)
    }

    @Test func aNewTrialNeedsATitle() throws {
        let db = try TestDatabase.make()
        let registration = TrialRegistration(repoPath: "/r", worktreePath: "/r", branch: "b", baseRef: "origin/main")
        #expect(throws: TrialError.missingTitle("r-b")) { try TrialRecords.register(registration, in: db) }
    }
}

struct ProjectRecordTests {
    @Test func roundTripsMembersInOrder() throws {
        let db = try TestDatabase.make()
        let project = Project(
            id: "p", name: "P", createdAt: TestDatabase.date, sessionIds: ["s2", "s1"], trialIds: ["t"],
            pullRequests: ["o/r#2", "o/r#1"], archived: true, detached: ["o/r#9"])
        try ProjectRecords.save(project, in: db)
        #expect(try ProjectRecords.all(in: db) == [project])
        var renamed = project
        renamed.name = "Q"
        renamed.sessionIds = ["s1"]
        try ProjectRecords.save(renamed, in: db)
        #expect(try ProjectRecords.record("p", in: db) == renamed)
    }

    @Test func createWritesNotesAndRejectsATakenId() throws {
        let db = try TestDatabase.make()
        let project = try ProjectRecords.create(name: "Bug hunt", in: db)
        #expect(project.id == "bug-hunt")
        #expect(try String(contentsOf: ProjectRecords.notesURL("bug-hunt", in: db), encoding: .utf8) == "# Bug hunt\n")
        #expect(try ProjectRecords.create(name: "Bug hunt", in: db).id == "bug-hunt-2")
        #expect(throws: ProjectError.idTaken("bug-hunt")) { try ProjectRecords.create(name: "X", id: "bug-hunt", in: db) }
        #expect(throws: ProjectError.invalidId("Not A Slug")) { try ProjectRecords.create(name: "X", id: "Not A Slug", in: db) }
    }

    @Test func joinTagsTrialsAndDeleteFreesThem() throws {
        let db = try TestDatabase.make()
        try ProjectRecords.save(Project(id: "p", name: "P", createdAt: TestDatabase.date, detached: ["t"]), in: db)
        try TrialRecords.save(LocalTrial(id: "t", repoPath: "/r", worktreePath: "/r", branch: "b", baseRef: "main", title: "T", body: "", createdAt: TestDatabase.date), in: db)
        let joined = try ProjectRecords.join("p", sessions: ["s"], trials: ["t"], pullRequests: ["O/R#3"], in: db)
        #expect(joined.sessionIds == ["s"] && joined.trialIds == ["t"] && joined.pullRequests == ["o/r#3"] && joined.detached.isEmpty)
        #expect(try ProjectRecords.join("p", sessions: ["s"], trials: ["t"], in: db) == joined)
        #expect(try TrialRecords.record("t", in: db)?.projectId == "p")
        #expect(try ProjectRecords.find(session: "s", pullRequest: nil, in: db)?.id == "p")
        #expect(try ProjectRecords.find(session: "other", pullRequest: "o/r#3", in: db)?.id == "p")
        #expect(throws: TrialError.notFound("nope")) { try ProjectRecords.join("p", trials: ["nope"], in: db) }

        try ProjectRecords.delete("p", in: db)
        #expect(try TrialRecords.record("t", in: db)?.projectId == nil)
        #expect(try db.query("SELECT * FROM project_members").isEmpty)
    }
}

struct ReplyRecordTests {
    @Test func repliesNeedTheReviewAndOneOfItsComments() throws {
        let db = try TestDatabase.make()
        let key = "Acme_infra_7"
        #expect(throws: ReplyError.noReview(key)) { try ReplyRecords.add(to: key, comment: nil, body: "Hi", in: db) }
        try TestDatabase.addReview(key, commentIds: ["c1"], in: db)
        #expect(throws: ReplyError.unknownComment("c9", known: ["c1"])) { try ReplyRecords.add(to: key, comment: "c9", body: "Hi", in: db) }
        #expect(throws: ReplyError.emptyBody) { try ReplyRecords.add(to: key, comment: nil, body: "  \n", in: db) }
        let reply = try ReplyRecords.add(to: "acme_INFRA_7", comment: "[c1]", body: " Fixed. ", commits: ["abc"], at: TestDatabase.date, in: db)
        #expect(reply.reviewKey == key && reply.comment == "c1" && reply.body == "Fixed." && reply.commits == ["abc"])
        #expect(try ReplyRecords.all(in: db) == [reply])
        try db.execute("DELETE FROM reviews")
        #expect(try ReplyRecords.all(in: db).isEmpty)
    }
}

struct DeepLinkTests {
    @Test func roundTripsTrialsAndProjects() throws {
        for link in [DeepLink.trial("my repo-gcamp-fix"), .project("bug-hunt")] {
            #expect(DeepLink(url: link.url) == link)
        }
        #expect(DeepLink.trial("myrepo-gcamp-fix").url.absoluteString == "lgtm://trial/myrepo-gcamp-fix")
        #expect(DeepLink(url: try #require(URL(string: "LGTM://Project/bug-hunt/"))) == nil)
        #expect(DeepLink(url: try #require(URL(string: "lgtm://inbox/1"))) == nil)
        #expect(DeepLink(url: try #require(URL(string: "lgtm://trial/"))) == nil)
    }

    @Test func sharedLinksGoThroughThePairedRelay() throws {
        let relay = try #require(LinkRelay.relay(paired: true, url: " https://relay.example "))
        #expect(DeepLink.trial("my repo-gcamp-fix").sharedURL(relay: relay).absoluteString == "https://relay.example/open/trial/my%20repo-gcamp-fix")
        let pr = DeepLink.pullRequest(PullRequestRef(repo: "acme/infra", number: 7))
        #expect(pr.sharedURL(relay: relay).absoluteString == "https://relay.example/open/pr/acme/infra/7")
        #expect(pr.sharedURL(relay: nil) == pr.webURL)
        #expect(LinkRelay.relay(paired: nil, url: "https://relay.example") == nil)
        #expect(LinkRelay.relay(paired: true, url: "relay.example") == nil)
        #expect(LinkRelay.current == nil)
    }

    @Test func readsWebRequests() {
        let link = DeepLink.trial("my repo-gcamp-fix")
        #expect(link.webURL.absoluteString == "http://127.0.0.1:47817/trial/my%20repo-gcamp-fix")
        let request = "GET \(link.webURL.path(percentEncoded: true)) HTTP/1.1\r\nHost: 127.0.0.1:47817"
        #expect(DeepLink(httpRequest: request) == link)
        #expect(DeepLink(httpRequest: request + "\r\nSec-Fetch-Site: none") == link)
        #expect(DeepLink(httpRequest: request + "\r\nsec-fetch-site: cross-site") == nil)
        #expect(DeepLink(httpRequest: "POST /project/bug-hunt HTTP/1.1") == nil)
        #expect(DeepLink(httpRequest: "GET /project/bug-hunt/x HTTP/1.1") == nil)
        #expect(DeepLink(httpRequest: "GET /favicon.ico HTTP/1.1") == nil)
        let pr = DeepLink.pullRequest(PullRequestRef(repo: "acme/infra", number: 7))
        #expect(pr.webURL.absoluteString == "http://127.0.0.1:47817/pr/acme/infra/7")
        #expect(DeepLink(url: pr.url) == pr && pr.url.absoluteString == "lgtm://pr/acme/infra/7")
        #expect(DeepLink(httpRequest: "GET /pr/acme/infra/7 HTTP/1.1") == pr)
        #expect(DeepLink(httpRequest: "GET /pr/acme/infra/x HTTP/1.1") == nil)
        #expect(DeepLink(httpRequest: "GET /pr/acme/7 HTTP/1.1") == nil)
    }
}
