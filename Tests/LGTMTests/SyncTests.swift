import Foundation
import Testing
@testable import LGTMSync
@testable import LGTMApp

struct SyncTests {
    static let key = PairingKey(data: Data(repeating: 7, count: 32))!
    static let relay = URL(string: "http://lgtm-relay.tailnet.ts.net:8787")!

    // MARK: - Pairing

    @Test func aPairingRoundTripsThroughItsQRCodeURL() throws {
        let pairing = Pairing(key: PairingKey.generate(), relay: Self.relay, macName: "Guillaume’s MacBook")
        #expect(pairing.url.scheme == "lgtm")
        #expect(Pairing(url: pairing.url) == pairing)
        let decoded = try JSONDecoder().decode(Pairing.self, from: JSONEncoder().encode(pairing))
        #expect(decoded == pairing)
    }

    @Test func aPairingURLNeedsAKeyAndAWebRelay() {
        #expect(Pairing(url: URL(string: "lgtm://pair?v=1&relay=http://r&key=short")!) == nil)
        let key = Self.key.encoded
        #expect(Pairing(url: URL(string: "lgtm://pair?v=1&relay=file:///tmp&key=\(key)")!) == nil)
        #expect(Pairing(url: URL(string: "lgtm://pair?v=2&relay=http://r&key=\(key)")!) == nil)
        #expect(Pairing(url: URL(string: "lgtm://pair?v=1&relay=http://r&key=\(key)")!)?.macName == "Mac")
    }

    @Test func theChannelIsDerivedHexTheRelayAccepts() {
        let channel = Self.key.channel
        #expect(channel.count == 32)
        #expect(channel.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        #expect(channel == PairingKey(data: Data(repeating: 7, count: 32))!.channel)
        #expect(channel != PairingKey.generate().channel)
        #expect(!channel.contains(Self.key.data.map { String(format: "%02x", $0) }.joined().prefix(8)))
    }

    // MARK: - Long polls

    @Test func aLongPollAsksTheRelayToHoldAndOutlastsIt() {
        let client = RelayClient(base: Self.relay, channel: Self.key.channel)
        let held = client.request("docs/index", waiting: LongPoll.hold)
        #expect(held.url?.query() == "wait=\(LongPoll.hold)")
        #expect(held.timeoutInterval > TimeInterval(LongPoll.hold))
        #expect(client.request("docs/index").url?.query() == nil)
    }

    @Test func thePhoneAsksAgainAtOnceUnlessTheRelayCannotHold() {
        #expect(LongPoll.pause(changed: true, after: .milliseconds(20)) == .zero)
        #expect(LongPoll.pause(changed: false, after: .seconds(LongPoll.hold)) == .zero)
        // A relay that answers "nothing new" at once would otherwise be asked without end.
        #expect(LongPoll.pause(changed: false, after: .milliseconds(20)) == .seconds(5))
        #expect(LongPoll.pause(failures: 1) == .seconds(5))
        #expect(LongPoll.pause(failures: 50) == .seconds(30))
    }

    // MARK: - Sealing

    @Test func sealedDocumentsOpenOnlyAsWhatTheyWereSealedFor() throws {
        let sealer = Sealer(key: Self.key)
        let plaintext = Data(String(repeating: "diff --git a/x b/x\n", count: 200).utf8)
        let sealed = try sealer.seal(plaintext, as: .document("review.a"))
        #expect(sealed.count < plaintext.count)
        #expect(try sealer.open(sealed, as: .document("review.a")) == plaintext)
        #expect(throws: SealingError.unauthentic) { try sealer.open(sealed, as: .document("review.b")) }
        #expect(throws: SealingError.unauthentic) { try sealer.open(sealed, as: .action("review.a")) }
        #expect(throws: SealingError.unauthentic) { try Sealer(key: PairingKey.generate()).open(sealed, as: .document("review.a")) }
        var tampered = sealed
        tampered[tampered.count / 2] ^= 1
        #expect(throws: SealingError.unauthentic) { try sealer.open(tampered, as: .document("review.a")) }
    }

    @Test func sealingTheSameContentTwiceDiffersButHashesTheSame() throws {
        let sealer = Sealer(key: Self.key)
        let plaintext = Data("same".utf8)
        #expect(try sealer.seal(plaintext, as: .document("index")) != sealer.seal(plaintext, as: .document("index")))
        #expect(sealer.hash(plaintext) == sealer.hash(plaintext))
        #expect(sealer.hash(plaintext) != Sealer(key: PairingKey.generate()).hash(plaintext))
        #expect(sealer.hash(plaintext).count == 32)
    }

    // MARK: - Protocol

    @Test func actionsRoundTripSealed() throws {
        let sealer = Sealer(key: Self.key)
        let action = RemoteAction(
            createdAt: Date(timeIntervalSince1970: 1_800_000_000), review: "owner_repo_12", target: .pullRequest(repo: "owner/repo", number: 12), headSha: "abc123",
            kind: .sendReview(comments: [.object(["id": .string("c1"), "text": .string("Why?")])], overall: "", toGitHub: true))
        let id = action.id.uuidString
        let sealed = try sealer.seal(action, as: .action(id))
        #expect(try sealer.open(RemoteAction.self, from: sealed, as: .action(id)) == action)
        let result = RemoteActionResult(
            id: action.id, outcome: .refused, message: "The branch moved.", finishedAt: Date(timeIntervalSince1970: 1_800_000_060))
        let sealedResult = try sealer.seal(result, as: .result(id))
        #expect(try sealer.open(RemoteActionResult.self, from: sealedResult, as: .result(id)) == result)
    }

    @Test func jsonValuesKeepIntegersAndNesting() throws {
        let json = Data(#"{"at":1734567890123,"ratio":0.5,"items":[true,null,"x"],"nested":{"k":"v"}}"#.utf8)
        let value = try JSONDecoder().decode(JSONValue.self, from: json)
        #expect(value["at"] == .int(1_734_567_890_123))
        #expect(value["ratio"] == .double(0.5))
        #expect(value["items"]?.arrayValue?.count == 3)
        let reencoded = try JSONDecoder().decode(JSONValue.self, from: SyncCoding.encoder.encode(value))
        #expect(reencoded == value)
        #expect(JSONValue(foundationObject: value.foundationObject) == value)
    }

    @Test func reviewDocumentIdsAreSafeForTheRelay() {
        #expect(DocumentID.review("owner_repo_12") == "review.owner_repo_12")
        #expect(DocumentID.review("trial_a/b c") == "review.trial_a-b-c")
    }

    @Test func pagesInlineTheirStylesAndScripts() {
        let files = [
            "page.html": #"<link rel="stylesheet" href="a.css"><script src="b.js"></script>"#,
            "a.css": "body{}", "b.js": "go()",
        ]
        let page = WebPage.assemble("page.html") { files[$0] }
        #expect(page == "<style>\nbody{}</style><script>\ngo()</script>")
    }
}

struct PhonePreferencesTests {
    @Test func theRelayIsAWebURLWithAHost() {
        #expect(PhonePreferences.relayURL(" http://relay.tailnet.ts.net:8787 ")?.port == 8787)
        #expect(PhonePreferences.relayURL("relay.tailnet.ts.net") == nil)
        #expect(PhonePreferences.relayURL("ftp://relay") == nil)
        #expect(PhonePreferences.relayURL("") == nil)
    }

    @Test func newTopicsAreUnguessable() {
        let topic = PhonePreferences.newTopic()
        #expect(topic.hasPrefix("lgtm-"))
        #expect(topic.count == 21)
        #expect(topic != PhonePreferences.newTopic())
    }
}

struct PhoneLinkTests {
    @Test(arguments: [
        ReviewTarget.trial("myrepo-gcamp-fix"), .trial("my repo-gcamp-fix"),
        .pullRequest(PullRequestRef(repo: "acme/infra", number: 7)),
    ])
    func theMacsReviewLinksOpenTheSameReviewOnThePhone(target: ReviewTarget) {
        #expect(PhoneLink(url: target.link.url) == .review(target.storageKey))
        #expect(PhoneLink(url: PhoneAlerts.reviewURL(target.storageKey)) == .review(target.storageKey))
    }

    @Test func otherLinksOpenTheListTheActivityOrNothing() throws {
        #expect(PhoneLink(url: DeepLink.project("bug-hunt").url) == .list)
        #expect(PhoneLink(url: try #require(URL(string: "lgtm://actions"))) == .activity)
        for text in ["lgtm://review/", "lgtm://pr/acme/infra/x", "lgtm://nope/1", "https://trial/a"] {
            #expect(PhoneLink(url: try #require(URL(string: text))) == nil)
        }
    }
}

struct PhoneAlertsTests {
    @Test func alertsNameTheReviewAndOpenItOnThePhone() throws {
        let message = PhoneAlerts.Message.claudeReplied(on: "repo#12", review: "owner_repo_12")
        #expect(message.text == "Claude replied on repo#12")
        #expect(message.click.absoluteString == "lgtm://review/owner_repo_12")
        let request = PhoneAlerts.request(for: message, topic: URL(string: "https://ntfy.example/lgtm-abc")!)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://ntfy.example/lgtm-abc")
        #expect(request.value(forHTTPHeaderField: "Click") == "lgtm://review/owner_repo_12")
        #expect(request.httpBody.map { String(decoding: $0, as: UTF8.self) } == "Claude replied on repo#12")
    }

    @Test func aDrainCountsWhatRan() {
        #expect(PhoneAlerts.Message.queuedActionsRan(1).text == "Your queued action ran")
        #expect(PhoneAlerts.Message.queuedActionsRan(3).text == "Your 3 queued actions ran")
    }
}
