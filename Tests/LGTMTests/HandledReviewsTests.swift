import Foundation
import Testing
@testable import LGTMApp

struct HandledReviewsTests {
    private let review = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func reconcileKeepsHandledUntilANewerReview() {
        let record = HandledRecord(reviewSubmittedAt: review, headOid: "aaa", handledAt: review)
        let pushed = pr(1, section: .changesRequested, requestedAt: review, head: "bbb")
        let rereviewed = pr(2, section: .changesRequested, requestedAt: review.addingTimeInterval(60), head: "aaa")
        let ciFailing = pr(3, section: .ciFailing, requestedAt: review, head: "aaa")
        let records = [pushed.id: record, rereviewed.id: record, ciFailing.id: record, "o/r#99": record]
        let result = HandledReviews.reconcile([pushed, rereviewed, ciFailing], records: records)
        let handled = Set(result.prs.filter(\.handled).map(\.id))

        // A new commit alone keeps it handled; a newer review reopens it and drops its record.
        #expect(handled.contains(pushed.id) && result.records[pushed.id] != nil)
        #expect(!handled.contains(rereviewed.id) && result.reopened == [rereviewed.id])
        #expect(result.records[rereviewed.id] == nil)
        // Handled only applies in Changes requested, but the record survives a detour through CI failing.
        #expect(!handled.contains(ciFailing.id) && result.records[ciFailing.id] != nil)
        #expect(result.records["o/r#99"] == nil)
        #expect(!result.prs[0].needsAttention && result.prs[1].needsAttention)
    }

    @Test func supersededByAnyReviewWithoutADate() {
        #expect(HandledRecord(reviewSubmittedAt: nil, headOid: nil, handledAt: review).isSuperseded(by: review))
        #expect(!HandledRecord(reviewSubmittedAt: review, headOid: "aaa", handledAt: review).isSuperseded(by: nil))
    }

    private func pr(_ number: Int, section: PRSection, requestedAt: Date, head: String) -> RemotePR {
        RemotePR(
            repo: "o/r", number: number, title: "PR \(number)", url: URL(string: "https://github.com/o/r/pull/\(number)")!,
            headRef: "b\(number)", isDraft: false, section: section, updatedAt: requestedAt, headOid: head,
            changesRequestedAt: requestedAt)
    }
}
