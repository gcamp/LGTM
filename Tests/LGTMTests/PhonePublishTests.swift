import Foundation
import Synchronization
import Testing
@testable import LGTMApp
import LGTMCore
import LGTMSync

/// An in-memory relay; each test has its own channel.
final class FakeRelay: URLProtocol, @unchecked Sendable {
    struct Channel {
        var documents: [String: (hash: String, body: Data)] = [:]
        var puts: [String] = []
        var failsDocument: String?
    }

    static let channels = Mutex<[String: Channel]>([:])

    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeRelay.self]
        return URLSession(configuration: configuration)
    }()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        // /v1/<channel>/docs[/<id>]
        let path = request.url!.path.split(separator: "/").map(String.init)
        let id = path.count > 3 ? path[3] : nil
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while case let read = stream.read(&buffer, maxLength: buffer.count), read > 0 { body.append(contentsOf: buffer[..<read]) }
            stream.close()
        }
        let (status, headers, data) = Self.channels.withLock { channels -> (Int, [String: String], Data) in
            var channel = channels[path[1], default: Channel()]
            defer { channels[path[1]] = channel }
            switch (request.httpMethod, id) {
            case ("PUT", let id?):
                if channel.failsDocument == id { return (500, [:], Data()) }
                channel.documents[id] = (request.value(forHTTPHeaderField: "X-LGTM-Hash") ?? "", body)
                channel.puts.append(id)
                return (200, [:], Data())
            case ("DELETE", let id?):
                channel.documents[id] = nil
                return (200, [:], Data())
            case (_, let id?):
                guard let document = channel.documents[id] else { return (404, [:], Data()) }
                return (200, ["X-LGTM-Hash": document.hash], document.body)
            default:
                let list = channel.documents.map { ["id": $0.key, "hash": $0.value.hash, "size": $0.value.body.count] as [String: Any] }
                return (200, [:], try! JSONSerialization.data(withJSONObject: list))
            }
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
struct PhonePublishTests {
    private let cacheFile = "published-\(UUID().uuidString).json"
    private let channel = SyncChannel(
        pairing: Pairing(key: .generate(), relay: URL(string: "https://relay.test")!, macName: "Mac"), session: FakeRelay.session)
    private let trial: LocalTrial
    private let db: Database

    init() async throws {
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent("lgtm-publish-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let git = ["git", "-c", "user.name=t", "-c", "user.email=t@t"]
        try await Shell.run(["git", "init", "-q", "-b", "main"], in: repo.path)
        try await Shell.run(git + ["commit", "-q", "--allow-empty", "-m", "base"], in: repo.path)
        try await Shell.run(["git", "checkout", "-q", "-b", "feature"], in: repo.path)
        try Data("hello\n".utf8).write(to: repo.appendingPathComponent("a.txt"))
        try await Shell.run(["git", "add", "."], in: repo.path)
        try await Shell.run(git + ["commit", "-q", "-m", "change"], in: repo.path)
        db = try TestDatabase.make()
        trial = LocalTrial(
            id: "publish-\(UUID().uuidString)", repoPath: repo.path, worktreePath: repo.path, branch: "feature", baseRef: "main",
            title: "Change", body: "", createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        // Loading a review reads its record back from the shared database.
        try TrialStore.save(trial)
    }

    /// As the app has it after a launch: nothing rendered yet.
    private func launch(title: String? = nil) -> RemotePublisher { launch(title: title, store: AppStore(db: db)) }

    private func launch(title: String? = nil, store: AppStore) -> RemotePublisher {
        var trial = trial
        if let title { trial.title = title }
        store.localTrials = [trial]
        let projects = ProjectStore(store: store, db: db)
        return RemotePublisher(
            projects: projects, actions: .offline(ReviewHub(store: store), QuickActionRunner(projects: projects)),
            issues: IssueConversations(), cacheFile: cacheFile)
    }

    /// What was uploaded since the last call, in order.
    private func puts() -> [String] {
        FakeRelay.channels.withLock { channels in
            defer { channels[channel.pairing.key.channel]?.puts = [] }
            return channels[channel.pairing.key.channel]?.puts ?? []
        }
    }

    private func row() async throws -> RemoteIndex.Item? {
        try await channel.document(RemoteIndex.self, id: DocumentID.index)?.value.sections.flatMap(\.items).first
    }

    private var review: String { DocumentID.review(ReviewTarget.trial(trial.id).storageKey) }

    @Test func aLaunchSendsTheListFirstAndOnlyRendersWhatChanged() async throws {
        try await launch().publish(to: channel)
        #expect(puts().filter { $0 == review }.count == 1)
        let first = try #require(try await row()?.document)

        try await launch().publish(to: channel)
        #expect(Set(puts()) == [DocumentID.index])
        #expect(try await row()?.document == first)

        // A changed review is listed as it is now, with the page the relay has, before it is rendered again.
        try await launch(title: "Renamed").publish(to: channel)
        let sent = puts()
        #expect(sent.first == DocumentID.index && sent.last == DocumentID.index)
        #expect(try await row()?.title == "Renamed")
    }

    @Test func anotherBuildRendersAgainButKeepsItsRowsOpenable() async throws {
        try await launch().publish(to: channel)
        var sent = try #require(LaunchCache.load(RemotePublisher.Sent.self, from: cacheFile))
        #expect(sent.reviews.count == 1 && sent.reviews.values.allSatisfy { $0.inputs != nil })
        sent.build = .distantPast
        sent.reviews[.trial(trial.id)]?.can.merge = true
        LaunchCache.save(sent, as: cacheFile)
        _ = puts()

        // The list goes out before the first review, so it shows what the last build knew: the page, and that it can merge.
        FakeRelay.channels.withLock { $0[channel.pairing.key.channel]?.failsDocument = review }
        try Data("changed\n".utf8).write(to: URL(fileURLWithPath: trial.worktreePath).appendingPathComponent("a.txt"))
        try await Shell.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qam", "more"], in: trial.worktreePath)
        await #expect(throws: RelayError.self) { try await launch().publish(to: channel) }
        #expect(puts() == [DocumentID.index])
        let listed = try #require(try await row())
        #expect(listed.document == sent.documents.values.first && listed.can.merge)
    }

    @Test func withNothingKeptTheOldListStaysUntilTheReviewsAreRendered() async throws {
        try await launch().publish(to: channel)
        _ = puts()
        LaunchCache.save(RemotePublisher.Sent(), as: cacheFile)
        try await launch(title: "Renamed").publish(to: channel)
        #expect(puts().filter { $0 == DocumentID.index }.count == 1)
        #expect(try await row()?.document != nil)
    }

    @Test func thePhoneGetsBothDiffsWhicheverTheMacShows() async throws {
        let model = ReviewModel(target: .trial(trial.id))
        await model.load()
        let unreviewed = try #require(await RemotePublisher.document(model: model, header: nil, hidingWhitespace: false))
        #expect(unreviewed.sinceLastReview == nil && !unreviewed.canToggleSinceLastReview)

        var reviewed = trial
        reviewed.reviewedHead = try await DiffLoader.revParse("feature", in: trial.worktreePath)
        try TrialStore.save(reviewed)
        try Data("later\n".utf8).write(to: URL(fileURLWithPath: trial.worktreePath).appendingPathComponent("b.txt"))
        try await Shell.run(["git", "add", "."], in: trial.worktreePath)
        try await Shell.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "more"], in: trial.worktreePath)

        var sent: [RemoteReview] = []
        for mode in [DiffMode.full, .sinceLastReview] {
            let model = ReviewModel(target: .trial(trial.id))
            model.mode = mode
            await model.load()
            #expect(model.diff?.mode == mode)
            let review = try #require(await RemotePublisher.document(model: model, header: nil, hidingWhitespace: false))
            let whole = try #require(review.diff(sinceLastReview: false)?["patch"]?.stringValue)
            let since = try #require(review.diff(sinceLastReview: true)?["patch"]?.stringValue)
            #expect(whole.contains("a.txt") && whole.contains("b.txt"))
            #expect(!since.contains("a.txt") && since.contains("b.txt"))
            #expect(review.canToggleSinceLastReview && review.headSha == model.diff?.tip)
            sent.append(review)
        }
        #expect(sent[0].sinceLastReview == sent[1].sinceLastReview)
        #expect(sent[0].diff?["patch"] == sent[1].diff?["patch"])

        // Reviewed up to here, though the Mac still shows the diff the review was about.
        let shown = ReviewModel(target: .trial(trial.id))
        shown.mode = .sinceLastReview
        await shown.load()
        reviewed.reviewedHead = shown.diff?.tip
        shown.refreshTrial(reviewed, projects: [])
        let done = try #require(await RemotePublisher.document(model: shown, header: nil, hidingWhitespace: false))
        #expect(done.sinceLastReview == nil && done.diff?["patch"]?.stringValue?.contains("a.txt") == true)
    }

    @Test func aChangeOnTheMacSendsTheListThenItsReview() async throws {
        let store = AppStore(db: db)
        let publisher = launch(store: store)
        // Nothing goes out before the first publish said what the relay has.
        try await publisher.publishIndexIfChanged(to: channel)
        #expect(puts().isEmpty && !publisher.hasUrgent)
        try await publisher.publish(to: channel)
        _ = puts()

        try await publisher.publishIndexIfChanged(to: channel)
        #expect(puts().isEmpty && !publisher.hasUrgent)

        store.snooze([.review(.trial(trial.id))], wake: .until(.now.addingTimeInterval(3600)), note: nil)
        try await publisher.publishIndexIfChanged(to: channel)
        #expect(puts() == [DocumentID.index])
        #expect(try await row()?.isSnoozed == true)
        #expect(try await row()?.document != nil)
        #expect(publisher.hasUrgent)
        try await publisher.publishUrgent(to: channel)
        #expect(!publisher.hasUrgent)
        #expect(puts().allSatisfy { $0 == review || $0 == DocumentID.index })
    }

    @Test func anActionFromThePhoneGetsANewerListEvenIfNothingChanged() async throws {
        let publisher = launch()
        try await publisher.publish(to: channel)
        let before = try #require(try await channel.document(RemoteIndex.self, id: DocumentID.index)?.value.generatedAt)
        _ = puts()
        publisher.actionRan(on: ReviewTarget.trial(trial.id).storageKey)
        try await publisher.publishIndexIfChanged(to: channel)
        #expect(puts() == [DocumentID.index])
        #expect(try #require(try await channel.document(RemoteIndex.self, id: DocumentID.index)?.value.generatedAt) > before)
        #expect(publisher.hasUrgent)
        try await publisher.publishIndexIfChanged(to: channel)
        #expect(puts().isEmpty)
    }

    @Test func aReviewPublishedAmidTheOthersStaysOnTheRelay() async throws {
        let store = AppStore(db: db)
        let publisher = launch(store: store)
        publisher.hurry(ReviewTarget.trial(trial.id).storageKey)
        try await publisher.publish(to: channel)
        #expect(puts().filter { $0 == review }.count == 1)
        #expect(try await row()?.document != nil)
        #expect(FakeRelay.channels.withLock { $0[channel.pairing.key.channel]?.documents[review] } != nil)
    }

    @Test func theListIsWatchedForWhateverItShows() async throws {
        let store = AppStore(db: db)
        let publisher = launch(store: store)
        let changes = publisher.changes()
        try await publisher.publish(to: channel)
        for snoozed in [true, false, true] {
            if snoozed {
                store.snooze([.review(.trial(trial.id))], wake: .until(.now.addingTimeInterval(3600)), note: nil)
            } else {
                store.unsnooze([.review(.trial(trial.id))])
            }
            for await _ in changes { break }
            try await publisher.publishIndexIfChanged(to: channel)
            #expect(try await row()?.isSnoozed == snoozed)
        }
    }

    @Test func onlyRowsThatChangedAreRenderedFirst() {
        func row(_ key: String, title: String = "T", document: String? = nil, merge: Bool = false, head: String? = nil) -> RemoteIndex.Item {
            RemoteIndex.Item(
                key: key, target: .trial(key), title: title, subtitle: "", status: nil, needsAttention: false, headSha: head, url: nil,
                updatedAt: .distantPast, document: document.map { DocumentRef(id: key, hash: $0) },
                can: { var can = RemoteIndex.Abilities(); can.merge = merge; return can }())
        }
        func thread(_ number: Int, at date: Date) -> RemoteIndex.InboxEntry {
            RemoteIndex.InboxEntry(
                id: "\(number)", title: "", subtitle: "", unread: true, url: nil, updatedAt: date, reviewKey: nil,
                target: .pullRequest(repo: "a/b", number: number))
        }
        func index(_ rows: [RemoteIndex.Item], _ inbox: [RemoteIndex.InboxEntry]) -> RemoteIndex {
            RemoteIndex(generatedAt: .now, macName: "Mac", sections: [.init(title: "P", items: rows)], inbox: inbox)
        }
        let old = index([row("same"), row("rendered"), row("renamed"), row("pushed", head: "1"), row("gone")], [thread(1, at: .distantPast), thread(2, at: .distantPast)])
        let new = index(
            [row("same"), row("rendered", document: "h", merge: true, head: "1"), row("renamed", title: "U"), row("pushed", head: "2"), row("new")],
            [thread(1, at: .distantPast), thread(2, at: .now), thread(3, at: .now)])
        #expect(RemotePublisher.changedReviews(from: old, to: new) == ["renamed", "pushed", "new", "a_b_2", "a_b_3"])
    }

    @Test func aRelayErrorDoesNotRenderEverythingAgain() async throws {
        let publisher = launch()
        try await publisher.publish(to: channel)
        _ = puts()
        publisher.reset()
        try await publisher.publish(to: channel)
        #expect(Set(puts()) == [DocumentID.index])
        // Pairing again starts from an empty relay, which needs all of it.
        FakeRelay.channels.withLock { $0[channel.pairing.key.channel] = nil }
        publisher.reset()
        try await publisher.publish(to: channel)
        #expect(puts().contains(review))
    }
}
