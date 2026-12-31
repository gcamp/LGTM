import Foundation
import Testing
import LGTMSync

/// The rules both lists share, on plain rows.
struct ReviewListTests {
    private enum State: CaseIterable { case actionable, waiting, snoozed, snoozedOnGroup }

    private struct Row: Equatable {
        var key: String
        var state: State

        var listed: ListedReview {
            ListedReview(
                key: key, isWaiting: state == .waiting, isSnoozed: state == .snoozed || state == .snoozedOnGroup,
                isSnoozedOnGroup: state == .snoozedOnGroup)
        }
    }

    /// `a`, `b` and `c` in every state, the first two in a group.
    private static var sections: [[Row]] {
        State.allCases.flatMap { a in State.allCases.flatMap { b in State.allCases.map { c in
            [Row(key: "a", state: a), Row(key: "c", state: c), Row(key: "b", state: b)]
        } } }
    }

    private static let group = ReviewGroup(name: "G", members: ["a", "b"])

    @Test(arguments: [true, false])
    func everyRowIsListedOnceAndAGroupFoldsOnlyWhole(keepsSnoozesApart: Bool) {
        for rows in Self.sections {
            let fold = ReviewFold(
                rows, groups: [Self.group], filter: SidebarFilter(), keepsSnoozesApart: keepsSnoozesApart, review: \.listed)
            let label = Comment(rawValue: rows.map { "\($0.key): \($0.state)" }.joined(separator: ", "))
            #expect(rows.filter { fold.top.contains($0) } == fold.top && rows.filter { fold.folded.contains($0) } == fold.folded, label)
            #expect(fold.top.count + fold.folded.count == rows.count && !fold.top.contains(where: fold.folded.contains), label)
            #expect(fold.folded == rows.filter { fold.waiting.contains($0) || fold.snoozed.contains($0) }, label)
            #expect(fold.visible == rows.filter { $0.state == .actionable }, label)

            let grouped = rows.filter { $0.key != "c" }
            let (shows, waits) = (grouped.contains { $0.state == .actionable }, grouped.contains { $0.state == .waiting })
            for row in rows {
                let inGroup = row.key != "c"
                let list = switch row.state {
                case .actionable: fold.top
                case .waiting: inGroup && shows ? fold.top : fold.waiting
                case .snoozed: fold.snoozed
                case .snoozedOnGroup: inGroup && shows ? fold.top : inGroup && waits ? fold.waiting : fold.snoozed
                }
                #expect(list.contains(row), label)
            }
        }
    }

    /// The one difference between the two lists: what a chosen status does to the snoozed rows it matches.
    @Test(arguments: [
        (filter: SidebarFilter(statuses: [.unread]), apart: true, visible: ["w"]),
        (filter: SidebarFilter(statuses: [.unread]), apart: false, visible: ["w", "s"]),
        (filter: SidebarFilter(statuses: [.snoozed]), apart: true, visible: ["w", "s"]),
        (filter: SidebarFilter(statuses: [.snoozed]), apart: false, visible: ["w", "s"]),
        (filter: SidebarFilter(priorities: [.high]), apart: true, visible: []),
        (filter: SidebarFilter(priorities: [.high]), apart: false, visible: []),
    ])
    func aChosenStatusRevealsWaitingRowsAndSnoozedOnesUnlessApart(filter: SidebarFilter, apart: Bool, visible: [String]) {
        let rows = [Row(key: "w", state: .waiting), Row(key: "s", state: .snoozed)]
        let fold = ReviewFold(rows, groups: [], filter: filter, keepsSnoozesApart: apart, review: \.listed)
        #expect(fold.visible.map(\.key) == visible && fold.top == fold.visible)
    }

    @Test func anEqualPriorityGoesToTheNewestAndAnEqualDateToTheName() {
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        let places = [
            ListPlace(priorities: [nil, .high], date: day.addingTimeInterval(-9), name: "urgent"),
            ListPlace(priorities: [.low], date: day.addingTimeInterval(-1), name: "low"),
            ListPlace(priorities: [], date: day, name: "b"), ListPlace(priorities: [nil], date: day, name: "a"),
        ]
        // In the order each sort puts them, so one of any two always goes first and the rows never swap between updates.
        for (sort, order) in [(SidebarSort.priority, [0, 1, 2, 3]), (.newest, [2, 3, 1, 0])] {
            for (index, first) in order.enumerated() {
                for second in order[(index + 1)...] {
                    #expect(sort.puts(places[first], before: places[second]) && !sort.puts(places[second], before: places[first]))
                }
            }
        }
    }
}
