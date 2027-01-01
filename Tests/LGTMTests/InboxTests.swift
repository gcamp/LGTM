import Foundation
import Testing
@testable import LGTMApp

struct InboxTests {
    static let threadJSON = """
        [{
          "id": "28052002817", "unread": true, "reason": "review_requested", "updated_at": "2026-12-10T19:06:10Z",
          "last_read_at": null,
          "subject": {
            "title": "import existing secrets into terraform",
            "url": "https://api.github.com/repos/Acme/Cloud-Infra/pulls/105",
            "latest_comment_url": "https://api.github.com/repos/Acme/Cloud-Infra/issues/comments/7597249705",
            "type": "PullRequest"
          },
          "repository": { "full_name": "Acme/Cloud-Infra", "html_url": "https://github.com/Acme/Cloud-Infra" },
          "url": "https://api.github.com/notifications/threads/28052002817"
        }, {
          "id": "1", "unread": true, "reason": "subscribed", "updated_at": "2026-12-09T10:00:00Z",
          "subject": { "title": "v2.0", "url": "https://api.github.com/repos/o/r/releases/123", "latest_comment_url": null, "type": "Release" },
          "repository": { "full_name": "o/r", "html_url": "https://github.com/o/r" }
        }]
        """

    @Test func mapsAThreadToAnInboxItem() throws {
        let items = try NotificationThread.decodeList(Data(Self.threadJSON.utf8)).map(\.item)
        let pr = try #require(items.first)
        #expect(pr.id == "28052002817")
        #expect(pr.kind == .pullRequest)
        #expect(pr.number == 105)
        #expect(pr.repo == "Acme/Cloud-Infra")
        #expect(pr.location == "Cloud-Infra#105")
        #expect(pr.reasonLabel == "Review requested")
        #expect(pr.url.absoluteString == "https://github.com/Acme/Cloud-Infra/pull/105#issuecomment-7597249705")
        #expect(pr.updatedAt == ISO8601DateFormatter().date(from: "2026-12-10T19:06:10Z"))
        let release = items[1]
        #expect(release.kind == .release)
        #expect(release.number == nil)
        #expect(release.detailsKey == nil)
        #expect(release.url.absoluteString == "https://github.com/o/r/releases")
    }

    @Test func convertsAPIURLsToPages() {
        let repo = URL(string: "https://github.com/o/r")!
        func html(_ api: String?, _ kind: InboxSubjectKind, comment: String? = nil) -> String {
            GitHubURL.html(subjectURL: api, latestCommentURL: comment, kind: kind, repository: repo).absoluteString
        }
        #expect(html("https://api.github.com/repos/o/r/pulls/7", .pullRequest) == "https://github.com/o/r/pull/7")
        #expect(html("https://api.github.com/repos/o/r/issues/7", .issue) == "https://github.com/o/r/issues/7")
        #expect(html("https://api.github.com/repos/o/r/commits/abc", .commit) == "https://github.com/o/r/commit/abc")
        #expect(html(nil, .discussion) == "https://github.com/o/r/discussions")
        #expect(html(nil, .checkSuite) == "https://github.com/o/r/actions")
        #expect(html(nil, .other) == "https://github.com/o/r")
        #expect(html(
            "https://api.github.com/repos/o/r/pulls/7", .pullRequest,
            comment: "https://api.github.com/repos/o/r/pulls/comments/99") == "https://github.com/o/r/pull/7#discussion_r99")
        // The latest comment url equals the subject's when the activity isn't a comment.
        #expect(html(
            "https://api.github.com/repos/o/r/pulls/7", .pullRequest,
            comment: "https://api.github.com/repos/o/r/pulls/7") == "https://github.com/o/r/pull/7")
    }

    @Test func labelsReasons() {
        #expect(InboxReason.label("review_requested") == "Review requested")
        #expect(InboxReason.label("mention") == "Mentioned")
        #expect(InboxReason.label("team_mention") == "Team mentioned")
        #expect(InboxReason.label("comment") == "Comment")
        #expect(InboxReason.label("ci_activity") == "CI")
        #expect(InboxReason.label("assign") == "Assigned")
        #expect(InboxReason.label("member_feature_requested") == "Member feature requested")
    }

    @Test func parsesGhIncludeOutput() throws {
        let text = "HTTP/2.0 304 Not Modified\nEtag: \"abc\"\r\nX-Poll-Interval: 60\r\n"
            + "Link: <https://api.github.com/notifications?all=false&per_page=50&page=2>; rel=\"next\", "
            + "<https://api.github.com/notifications?page=3>; rel=\"last\"\r\n\r\n[]"
        let response = try #require(HTTPResponse.parse(text))
        #expect(response.status == 304)
        #expect(response.headers["etag"] == "\"abc\"")
        #expect(response.headers["x-poll-interval"] == "60")
        #expect(response.body == "[]")
        #expect(HTTPResponse.nextPagePath(response.headers["link"]) == "notifications?all=false&per_page=50&page=2")
        #expect(HTTPResponse.nextPagePath("<https://api.github.com/notifications?page=1>; rel=\"prev\"") == nil)
        #expect(HTTPResponse.parse("not http") == nil)
    }

    @Test func sendsValidatorsAndHonorsThePollInterval() {
        let validators = InboxValidators(etag: "W/\"e\"", lastModified: "Thu, 10 Dec 2026 20:52:33 GMT")
        #expect(NotificationsClient.requestArguments(path: "notifications", validators: validators) == [
            "gh", "api", "-i", "notifications",
            "-H", "If-None-Match: W/\"e\"", "-H", "If-Modified-Since: Thu, 10 Dec 2026 20:52:33 GMT",
        ])
        #expect(NotificationsClient.requestArguments(path: "notifications", validators: nil) == ["gh", "api", "-i", "notifications"])
        #expect(InboxPolling.interval(header: "120") == 120)
        #expect(InboxPolling.interval(header: nil) == 60)
        #expect(InboxPolling.interval(header: "5") == 30)
        #expect(InboxPolling.interval(header: "soon") == 60)
    }

    @Test func readAndDoneCommandsTargetTheThread() {
        #expect(NotificationsClient.markReadCommand("42") == ["gh", "api", "--method", "PATCH", "notifications/threads/42"])
        #expect(NotificationsClient.markDoneCommand("42") == ["gh", "api", "--method", "DELETE", "notifications/threads/42"])
        #expect(NotificationsClient.markDoneCommand("../user").last == "notifications/threads/invalid")
    }

    @Test func addsTheNotificationReferrer() {
        // Gitify's test vector.
        let id = "MDE4Ok5vdGlmaWNhdGlvblRocmVhZDEzODY2MTA5NjoxMjM0NTY3ODk="
        #expect(NotificationReferrer.id(threadId: "138661096", userId: 123456789) == id)
        let referrer = "notification_referrer_id=MDE4Ok5vdGlmaWNhdGlvblRocmVhZDEzODY2MTA5NjoxMjM0NTY3ODk%3D"
        let page = URL(string: "https://github.com/o/r/pull/1#issuecomment-5")!
        #expect(NotificationReferrer.url(page, threadId: "138661096", userId: 123456789).absoluteString
            == "https://github.com/o/r/pull/1?\(referrer)#issuecomment-5")
        let query = URL(string: "https://github.com/o/r/issues/2?tab=files")!
        #expect(NotificationReferrer.url(query, threadId: "138661096", userId: 123456789).absoluteString
            == "https://github.com/o/r/issues/2?tab=files&\(referrer)")
        #expect(NotificationReferrer.url(page, threadId: "138661096", userId: nil) == page)
    }

    @Test func readsTheThreadBackFromTheReferrer() throws {
        let page = NotificationReferrer.url(
            try #require(URL(string: "https://github.com/o/r/pull/1?tab=files#diff")), threadId: "27875423927", userId: 129745)
        #expect(NotificationReferrer.threadId(in: page) == "27875423927")
        let fromGitHub = try #require(URL(string: "https://github.com/notifications/beta/shelf?notification_referrer_id=MDE4Ok5vdGlmaWNhdGlvblRocmVhZDI3ODc1NDIzOTI3OjEyOTc0NQ%3D%3D"))
        #expect(NotificationReferrer.threadId(in: fromGitHub) == "27875423927")
        #expect(NotificationReferrer.threadId(in: try #require(URL(string: "https://github.com/o/r/pull/1"))) == nil)
        #expect(NotificationReferrer.threadId(in: try #require(URL(string: "https://github.com/o/r/pull/1?notification_referrer_id=bm9wZQ"))) == nil)
    }

    @Test func recognisesTheNotificationBarDone() throws {
        let done = [
            "https://github.com/notifications/beta/archive", "https://github.com/notifications/beta/archive?shelf_bar=true",
            "https://github.com/notifications/mark_as_done",
        ]
        let other = [
            "https://github.com/notifications/beta/unarchive", "https://github.com/notifications/beta/mark?shelf_bar=true",
            "https://github.com/notifications/beta/unsubscribe", "https://github.com/notifications",
            "https://github.com/o/r/archive", "https://evil.example/notifications/beta/archive",
            "http://github.com/notifications/beta/archive",
        ]
        let pattern = try Regex(InboxDoneAction.pathPattern)
        for string in done {
            let url = try #require(URL(string: string))
            #expect(InboxDoneAction.matches(url), "\(string)")
            #expect(url.path().wholeMatch(of: pattern) != nil, "\(string)")
        }
        for string in other {
            let url = try #require(URL(string: string))
            #expect(!InboxDoneAction.matches(url), "\(string)")
            if url.host() == "github.com" && url.scheme == "https" {
                #expect(url.path().wholeMatch(of: pattern) == nil, "\(string)")
            }
        }
    }

    @Test func localMarksHoldUntilTheThreadMoves() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let a = item("1", at: now), b = item("2", at: now)
        var overrides = InboxOverrides()
        overrides.done["1"] = now
        overrides.read["2"] = now
        #expect(overrides.apply(to: [a, b]).map(\.id) == ["2"])
        #expect(overrides.apply(to: [a, b]).first?.unread == false)
        let moved = [item("1", at: now.addingTimeInterval(60)), item("2", at: now.addingTimeInterval(60))]
        #expect(overrides.apply(to: moved).map(\.unread) == [true, true])
        overrides.prune(keeping: [b])
        #expect(overrides.done.isEmpty && overrides.read.keys.sorted() == ["2"])
    }

    // Approving or commenting moves the thread on GitHub but leaves it read.
    @Test func ownActivityDoesNotReopenADoneThread() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var overrides = InboxOverrides()
        overrides.done["1"] = now
        var approved = item("1", at: now.addingTimeInterval(30))
        approved.unread = false
        overrides.prune(keeping: [approved])
        #expect(overrides.apply(to: [approved]).isEmpty)

        // Someone else's comment makes it unread: it comes back, and stays once read.
        let commented = item("1", at: now.addingTimeInterval(60))
        overrides.prune(keeping: [commented])
        #expect(overrides.apply(to: [commented]).map(\.id) == ["1"])
        var read = commented
        read.unread = false
        #expect(overrides.apply(to: [read]).map(\.id) == ["1"])
    }

    // GitHub keeps listing threads marked done, so the marks have to survive a restart.
    @Test func doneMarksSurviveARestart() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let db = try TestDatabase.make()
        InboxDoneMarks.save(["1": now], in: db)
        let restored = InboxOverrides(done: InboxDoneMarks.load(in: try Database(path: db.path)))
        #expect(restored.apply(to: [item("1", at: now), item("2", at: now)]).map(\.id) == ["2"])
        #expect(restored.apply(to: [item("1", at: now.addingTimeInterval(60))]).map(\.id) == ["1"])
    }

    @Test func mapsReadAndUnreadThreads() throws {
        let json = Self.threadJSON.replacingOccurrences(of: #""id": "1", "unread": true"#, with: #""id": "1", "unread": false"#)
        let items = try NotificationThread.decodeList(Data(json.utf8)).map(\.item)
        #expect(items.map(\.unread) == [true, false])
        #expect(items.map(\.rowOpacity) == [1, 0.6])
        #expect(items.allSatisfy { !$0.doneOnGitHub })
        #expect(NotificationsClient.firstPage.contains("all=true"))
    }

    @Test func keepsTheHeldThreadWhenAPollDropsIt() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let newest = item("1", at: now.addingTimeInterval(120)), open = item("2", at: now.addingTimeInterval(60)), oldest = item("3", at: now)
        var overrides = InboxOverrides()
        overrides.read["2"] = open.updatedAt
        let previous = overrides.apply(to: [newest, open, oldest], holding: ["2"], previous: [])
        #expect(previous.map(\.unread) == [true, false, true])

        // Done on github.com: the next poll no longer lists it, but it stays in place, read, while selected.
        let polled = overrides.apply(to: [newest, oldest], holding: ["2"], previous: previous)
        #expect(polled.map(\.id) == ["1", "2", "3"])
        #expect(polled.map(\.doneOnGitHub) == [false, true, false])
        #expect(polled[1].unread == false)
        #expect(overrides.apply(to: [newest, oldest], holding: ["2"], previous: polled).map(\.id) == ["1", "2", "3"])

        // Selecting another thread lets it go; marking it done here removes it even while held.
        #expect(overrides.apply(to: [newest, oldest], holding: ["1"], previous: polled).map(\.id) == ["1", "3"])
        overrides.done["2"] = open.updatedAt
        #expect(overrides.apply(to: [newest, oldest], holding: ["2"], previous: polled).map(\.id) == ["1", "3"])
    }

    @MainActor @Test func badgeCountsThreadsByReadState() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var read = item("2", at: now)
        read.unread = false
        var gone = item("3", at: now)
        gone.unread = false
        gone.doneOnGitHub = true
        let store = AppStore(db: try TestDatabase.make())
        store.inbox = [item("1", at: now), read, gone, item("4", at: now)]
        #expect(store.unreadInbox.map(\.id) == ["1", "4"])
        let hub = ReviewHub(store: store)
        #expect(hub.badgeCount(inbox: .unread, rows: .needsMe) == 2)
        #expect(hub.badgeCount(inbox: .all, rows: .needsMe) == 3)
        #expect(hub.badgeCount(inbox: .nothing, rows: .needsMe) == 0)
    }

    @MainActor @Test func markingAllDoneAsksOnlyForSeveralThreads() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(!InboxPoller.confirmsMarkingAllDone([item("1", at: now)]))
        let store = AppStore(db: try TestDatabase.make())
        store.inbox = [item("1", at: now), item("2", at: now)]
        let hub = ReviewHub(store: store)
        hub.markAllInboxDone(InboxPoller(store: store))
        #expect(hub.confirmingAllInboxDone)
        #expect(store.inbox.count == 2)
    }

    @Test func announcesOnlyNewOrUpdatedThreads() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let items = [item("1", at: now), item("2", at: now.addingTimeInterval(60)), item("3", at: now)]
        let previous = ["1": now, "2": now]
        #expect(InboxOverrides.newThreads(in: items, previous: previous).map(\.id) == ["2", "3"])
    }

    @Test func buildsOneAliasedQueryAndReadsPartialResults() throws {
        let now = Date.now
        var issue = item("2", at: now)
        issue.kind = .issue
        var release = item("3", at: now)
        release.kind = .release
        release.number = nil
        let batch = [item("1", at: now), issue, release]
        let (query, variables) = try #require(NotificationsClient.enrichmentQuery(for: batch))
        #expect(query.hasPrefix("query($owner0: String!, $name0: String!, $owner1: String!, $name1: String!)"))
        #expect(query.contains("n0: repository(owner: $owner0, name: $name0) { pullRequest(number: 1)"))
        #expect(query.contains("n1: repository(owner: $owner1, name: $name1) { issue(number: 1)"))
        #expect(!query.contains("n2:"))
        #expect(GraphQL.arguments("q", variables).suffix(4) == ["-f", "owner1=o", "-f", "name1=r"])
        let json = """
            {"data": {
              "n0": {"pullRequest": {"state": "OPEN", "isDraft": false, "author": {"login": "a"},
                     "commits": {"nodes": [{"commit": {"statusCheckRollup": {"state": "FAILURE"}}}]}}},
              "n1": null
            }, "errors": [{"message": "Could not resolve to a Repository"}]}
            """
        let details = NotificationsClient.parseDetails(Data(json.utf8), batch: batch)
        #expect(details["1"] == InboxDetails(state: .open, ci: .failing, author: "a"))
        #expect(details["2"] == nil)
    }

    private func item(_ id: String, at date: Date) -> InboxItem {
        InboxItem(
            id: id, reason: "mention", kind: .pullRequest, title: "T\(id)", repo: "o/r", number: 1,
            url: URL(string: "https://github.com/o/r/pull/1")!, updatedAt: date, unread: true)
    }
}
