import LGTMSync
import SwiftUI

/// The list's status filter, the Mac's without Needs Me: All, Needs Me Now, Unread, or one status. Stored by name.
enum ListFilter: Hashable, RawRepresentable {
    case all, needsMeNow, status(SidebarStatus)

    static let storageKey = "listFilter"
    static let unread = ListFilter.status(.unread)
    static let presets: [ListFilter] = [.all, .needsMeNow, .unread]

    /// The statuses the menu offers one at a time, in the order of the Mac's filter popover.
    static let menuStatuses: [SidebarStatus] = [
        .notReviewed, .claudeReplied, .newCommits, .ciFailing, .changesRequested, .myTurn, .readyToMerge,
        .waitingOnClaude, .quickActionRunning, .draft, .awaitingReview, .handled, .snoozed,
    ]

    init(rawValue: String) {
        switch rawValue {
        // "needsMe" was stored by the preset this one replaced.
        case "needsMeNow", "needsMe": self = .needsMeNow
        default: self = SidebarStatus(rawValue: rawValue).map(ListFilter.status) ?? .all
        }
    }

    var rawValue: String {
        switch self {
        case .all: ""
        case .needsMeNow: "needsMeNow"
        case .status(let status): status.rawValue
        }
    }

    var statuses: Set<SidebarStatus> {
        switch self {
        case .all: []
        case .needsMeNow: SidebarStatus.needsMeNow
        case .status(let status): [status]
        }
    }

    var title: String {
        switch self {
        case .all: "All"
        case .needsMeNow: "Needs Me Now"
        case .status(let status): status.title
        }
    }
}

/// The bottom of the list, as on the Mac: All, Needs Me Now and Unread, and a menu for one status at a time.
struct ListFilterBar: View {
    @Binding var filter: ListFilter
    let index: RemoteIndex

    var body: some View {
        ViewThatFits(in: .horizontal) {
            bar(padding: 12)
            bar(padding: 8)
            bar(padding: 8, showsCounts: false)
        }
        .padding(4)
        // Clear glass lets the rows scrolling under it wash out the labels.
        .glassEffect(.regular.tint(Color(uiColor: .secondarySystemGroupedBackground).opacity(0.85)), in: .capsule)
        .overlay(Capsule().strokeBorder(Color(uiColor: .separator)))
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
    }

    /// Packed tighter, then without counts, when a chosen status or a narrow phone leaves less room.
    private func bar(padding: CGFloat, showsCounts: Bool = true) -> some View {
        HStack(spacing: 4) {
            ForEach(ListFilter.presets, id: \.self) { preset in
                presetButton(preset, padding: padding, showsCount: showsCounts)
            }
            Spacer(minLength: 0)
            statusMenu
        }
    }

    private func presetButton(_ preset: ListFilter, padding: CGFloat, showsCount: Bool) -> some View {
        let selected = filter == preset
        let count = preset == .all || !showsCount ? 0 : index.count(matching: preset.statuses)
        return Button {
            filter = preset
        } label: {
            HStack(spacing: 5) {
                Text(preset.title)
                if count > 0 {
                    Text("\(count)").monospacedDigit().opacity(selected ? 1 : 0.75)
                }
            }
            .font(.subheadline.weight(.medium))
            .lineLimit(1)
            .foregroundStyle(selected ? Color.white : Color(uiColor: .label))
            .padding(.horizontal, padding)
            .frame(height: 34)
            .background(selected ? Color.accentColor : .clear, in: .capsule)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// The statuses some row has, and the chosen one even when none does any more.
    private var statusMenu: some View {
        let isStatus = !ListFilter.presets.contains(filter)
        return Menu {
            Picker("Status", selection: $filter) {
                ForEach(ListFilter.menuStatuses, id: \.self) { status in
                    let count = index.count(matching: [status])
                    if count > 0 || filter == .status(status) {
                        Text("\(status.title) (\(count))").tag(ListFilter.status(status))
                    }
                }
            }
        } label: {
            Group {
                if isStatus {
                    Text(filter.title)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .frame(height: 34)
                        .background(Color.accentColor, in: .capsule)
                } else {
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(.body.weight(.medium))
                        .frame(width: 40, height: 34)
                }
            }
            .contentShape(.capsule)
        }
        .accessibilityLabel("Filter by Status")
    }
}
