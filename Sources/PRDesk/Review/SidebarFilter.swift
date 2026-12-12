import SwiftUI

/// A status the sidebar can filter reviews and PRs by.
enum SidebarStatus: String, CaseIterable, Hashable {
    case notReviewed, waitingOnClaude, newCommits, quickActionRunning, draft, ciFailing, changesRequested, handled,
         awaitingReview, readyToMerge

    var title: String {
        switch self {
        case .notReviewed: "Not Reviewed"
        case .waitingOnClaude: "Waiting on Claude"
        case .newCommits: "New Commits"
        case .quickActionRunning: "Quick Action Running"
        case .draft: "Draft"
        case .ciFailing: "CI Failing"
        case .changesRequested: "Changes Requested"
        case .handled: "Handled"
        case .awaitingReview: "Awaiting Review"
        case .readyToMerge: "Ready to Merge"
        }
    }

    /// What `ReviewHub.needsAttention` counts: reviews to do and PRs waiting on the user.
    static let needsMe: Set<SidebarStatus> = [.notReviewed, .newCommits, .ciFailing, .changesRequested, .readyToMerge]

    /// Every status an item has; a draft PR carries both `.draft` and its review status.
    static func of(_ item: ProjectItem, review: ReviewStatus, quickActionRunning: Bool) -> Set<SidebarStatus> {
        var statuses: Set<SidebarStatus> = quickActionRunning ? [.quickActionRunning] : []
        if case .pullRequest(let pr) = item, pr.section != .draft {
            if pr.handled {
                statuses.insert(.handled)
            } else {
                switch pr.section {
                case .ciFailing: statuses.insert(.ciFailing)
                case .changesRequested: statuses.insert(.changesRequested)
                case .awaitingReview: statuses.insert(.awaitingReview)
                case .readyToMerge: statuses.insert(.readyToMerge)
                case .draft: break
                }
            }
            return statuses
        }
        if case .pullRequest = item { statuses.insert(.draft) }
        switch review {
        case .unreviewed: statuses.insert(.notReviewed)
        case .waiting: statuses.insert(.waitingOnClaude)
        case .newCommits: statuses.insert(.newCommits)
        }
        return statuses
    }
}

/// The sidebar's status filter, OR-combined; empty shows everything. Stored in @AppStorage as comma-separated names.
struct SidebarFilter: RawRepresentable, Equatable {
    static let storageKey = "sidebarFilter"
    var statuses: Set<SidebarStatus> = []

    init(statuses: Set<SidebarStatus> = []) {
        self.statuses = statuses
    }

    init(rawValue: String) {
        statuses = Set(rawValue.split(separator: ",").compactMap { SidebarStatus(rawValue: String($0)) })
    }

    var rawValue: String {
        SidebarStatus.allCases.filter(statuses.contains).map(\.rawValue).joined(separator: ",")
    }

    var isActive: Bool { !statuses.isEmpty }
    var isNeedsMe: Bool { statuses == SidebarStatus.needsMe }

    var summary: String {
        if isNeedsMe { return "Needs Me" }
        let titles = SidebarStatus.allCases.filter(statuses.contains).map(\.title)
        return titles.count <= 2 ? titles.joined(separator: ", ") : "\(titles.count) statuses"
    }

    func matches(_ statuses: Set<SidebarStatus>) -> Bool {
        !isActive || !self.statuses.isDisjoint(with: statuses)
    }

    /// Hides non-matching items and the projects left empty, except what `keeping` holds.
    func apply(
        to sidebar: SidebarGrouping, statuses: [ReviewTarget: Set<SidebarStatus>], keeping selection: Set<SidebarSelection>
    ) -> SidebarGrouping {
        guard isActive else { return sidebar }
        var result = SidebarGrouping()
        result.loose = sidebar.loose.filter { isVisible($0, statuses: statuses, selection: selection) }
        for var group in sidebar.groups {
            group.items = group.items.filter { isVisible($0, statuses: statuses, selection: selection) }
            if !group.items.isEmpty || selection.contains(.project(group.id)) { result.groups.append(group) }
        }
        return result
    }

    private func isVisible(
        _ item: ProjectItem, statuses: [ReviewTarget: Set<SidebarStatus>], selection: Set<SidebarSelection>
    ) -> Bool {
        selection.contains(.review(item.target)) || matches(statuses[item.target] ?? [])
    }
}

/// How many sidebar items carry each status, for the filter menu.
struct SidebarStatusCounts: Equatable {
    var byStatus: [SidebarStatus: Int] = [:]
    var needsMe = 0

    init(_ statuses: some Collection<Set<SidebarStatus>>) {
        for set in statuses {
            for status in set { byStatus[status, default: 0] += 1 }
            if !set.isDisjoint(with: SidebarStatus.needsMe) { needsMe += 1 }
        }
    }
}

extension ReviewHub {
    /// Every sidebar item's statuses, by review.
    func sidebarStatuses(_ sidebar: SidebarGrouping, quickActions: QuickActionRunner) -> [ReviewTarget: Set<SidebarStatus>] {
        var result: [ReviewTarget: Set<SidebarStatus>] = [:]
        for item in sidebar.groups.flatMap(\.items) + sidebar.loose {
            result[item.target] = SidebarStatus.of(
                item, review: status(for: item.target), quickActionRunning: quickActions.activeRun(for: item.target) != nil)
        }
        return result
    }
}

/// The filter button and its "Filtered: …" chip, at the bottom of the sidebar.
struct SidebarFilterBar: View {
    @Binding var filter: SidebarFilter
    let counts: SidebarStatusCounts

    var body: some View {
        HStack(spacing: 6) {
            Menu {
                Toggle("Needs Me  \(counts.needsMe)", isOn: needsMeBinding)
                Divider()
                ForEach(SidebarStatus.allCases, id: \.self) { status in
                    Toggle("\(status.title)  \(counts.byStatus[status] ?? 0)", isOn: binding(for: status))
                }
                Divider()
                Button("Clear Filter") { filter = SidebarFilter() }
                    .disabled(!filter.isActive)
            } label: {
                Image(systemName: filter.isActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    .foregroundStyle(filter.isActive ? Color.accentColor : .secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Filter by status")
            if filter.isActive {
                Button {
                    filter = SidebarFilter()
                } label: {
                    HStack(spacing: 3) {
                        Text("Filtered: \(filter.summary)").lineLimit(1)
                        Image(systemName: "xmark.circle.fill")
                    }
                    .font(.caption)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.15), in: .capsule)
                }
                .buttonStyle(.plain)
                .help("Clear the filter")
            }
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private var needsMeBinding: Binding<Bool> {
        Binding(get: { filter.isNeedsMe }, set: { filter = SidebarFilter(statuses: $0 ? SidebarStatus.needsMe : []) })
    }

    private func binding(for status: SidebarStatus) -> Binding<Bool> {
        Binding(get: { filter.statuses.contains(status) }, set: { isOn in
            if isOn { filter.statuses.insert(status) } else { filter.statuses.remove(status) }
        })
    }
}
