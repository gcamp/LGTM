import SwiftUI

/// A status the sidebar can filter reviews and PRs by.
enum SidebarStatus: String, CaseIterable, Hashable {
    case unread, notReviewed, waitingOnClaude, newCommits, quickActionRunning, draft, ciFailing, changesRequested, handled,
         awaitingReview, myTurn, readyToMerge, snoozed

    var title: String {
        switch self {
        case .unread: "Unread"
        case .notReviewed: "Not Reviewed"
        case .waitingOnClaude: "Waiting on Claude"
        case .newCommits: "New Commits"
        case .quickActionRunning: "Quick Action Running"
        case .draft: "Draft"
        case .ciFailing: "CI Failing"
        case .changesRequested: "Changes Requested"
        case .handled: "Handled"
        case .awaitingReview: "Awaiting Review"
        case .myTurn: "My Turn"
        case .readyToMerge: "Ready to Merge"
        case .snoozed: "Snoozed"
        }
    }

    /// The Needs Me preset: reviews to do and PRs waiting on the user.
    static let needsMe: Set<SidebarStatus> = [.notReviewed, .newCommits, .ciFailing, .changesRequested, .myTurn, .readyToMerge]

    /// Every status an item has; a draft PR carries both `.draft` and its review status. A snoozed item is only snoozed,
    /// and `.unread` (an unread GitHub notification on its row) goes with any of them.
    static func of(
        _ item: ProjectItem, review: ReviewStatus, quickActionRunning: Bool, snoozed: Bool = false, unread: Bool = false
    ) -> Set<SidebarStatus> {
        var statuses: Set<SidebarStatus> = quickActionRunning ? [.quickActionRunning] : []
        if unread { statuses.insert(.unread) }
        if snoozed { return statuses.union([.snoozed]) }
        if case .pullRequest(let pr) = item, pr.section != .draft {
            if pr.handled {
                statuses.insert(.handled)
            } else {
                switch pr.section {
                case .ciFailing: statuses.insert(.ciFailing)
                case .changesRequested: statuses.insert(.changesRequested)
                case .awaitingReview: statuses.insert(pr.myTurn ? .myTurn : .awaitingReview)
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

/// The sidebar's status filter, OR-combined; empty shows everything. Stored in @AppStorage as comma-separated names,
/// or "needsMe" for the preset so it keeps up as statuses join it.
struct SidebarFilter: RawRepresentable, Equatable {
    static let storageKey = "sidebarFilter"
    private static let needsMeRawValue = "needsMe"
    var statuses: Set<SidebarStatus> = []

    init(statuses: Set<SidebarStatus> = []) {
        self.statuses = statuses
    }

    init(rawValue: String) {
        statuses = Set(rawValue.split(separator: ",").compactMap { SidebarStatus(rawValue: String($0)) })
        // The preset was stored as its statuses before My Turn joined it.
        if rawValue == Self.needsMeRawValue || statuses == SidebarStatus.needsMe.subtracting([.myTurn]) {
            statuses = SidebarStatus.needsMe
        }
    }

    var rawValue: String {
        if isNeedsMe { return Self.needsMeRawValue }
        return SidebarStatus.allCases.filter(statuses.contains).map(\.rawValue).joined(separator: ",")
    }

    var isActive: Bool { !statuses.isEmpty }
    var isNeedsMe: Bool { statuses == SidebarStatus.needsMe }
    var isUnread: Bool { statuses == [.unread] }

    var summary: String {
        if isNeedsMe { return "Needs Me" }
        let titles = SidebarStatus.allCases.filter(statuses.contains).map(\.title)
        return titles.count <= 2 ? titles.joined(separator: ", ") : "\(titles.count) statuses"
    }

    func matches(_ statuses: Set<SidebarStatus>) -> Bool {
        !isActive || !self.statuses.isDisjoint(with: statuses)
    }

    /// The inbox threads it leaves: only Unread narrows the inbox, to unread threads and the `selected` ones.
    func inbox(_ items: [InboxItem], selected: Set<InboxItem.ID>) -> [InboxItem] {
        guard statuses.contains(.unread) else { return items }
        return items.filter { $0.unread || selected.contains($0.id) }
    }

    /// The selected rows it shows on their own merits rather than for being selected.
    func matching(
        _ selection: Set<SidebarSelection>, statuses: [ReviewTarget: Set<SidebarStatus>], notified: Set<ReviewTarget>,
        inbox items: [InboxItem]
    ) -> Set<SidebarSelection> {
        let inboxIds = Set(inbox(items, selected: []).map(\.id))
        return selection.filter { selected in
            switch selected {
            case .review(let target): notified.contains(target) || matches(statuses[target] ?? [])
            case .inbox(let id): inboxIds.contains(id)
            case .project: !isActive
            }
        }
    }

    /// Hides non-matching items and the projects left empty, except what `keeping` holds and `notified` rows.
    func apply(
        to sidebar: SidebarGrouping, statuses: [ReviewTarget: Set<SidebarStatus>], keeping selection: Set<SidebarSelection>,
        notified: Set<ReviewTarget> = []
    ) -> SidebarGrouping {
        guard isActive else { return sidebar }
        var result = SidebarGrouping()
        result.loose = sidebar.loose.filter { isVisible($0, statuses: statuses, selection: selection, notified: notified) }
        for var group in sidebar.groups {
            group.items = group.items.filter { isVisible($0, statuses: statuses, selection: selection, notified: notified) }
            if !group.items.isEmpty || selection.contains(.project(group.id)) { result.groups.append(group) }
        }
        return result
    }

    private func isVisible(
        _ item: ProjectItem, statuses: [ReviewTarget: Set<SidebarStatus>], selection: Set<SidebarSelection>,
        notified: Set<ReviewTarget>
    ) -> Bool {
        selection.contains(.review(item.target)) || notified.contains(item.target) || matches(statuses[item.target] ?? [])
    }
}

/// How many sidebar items carry each status, for the filter menu.
struct SidebarStatusCounts: Equatable {
    var byStatus: [SidebarStatus: Int] = [:]
    var needsMe = 0

    /// `unreadInbox` adds the inbox's unread threads to the rows' Unread count.
    init(_ statuses: some Collection<Set<SidebarStatus>>, unreadInbox: Int = 0) {
        for set in statuses {
            for status in set { byStatus[status, default: 0] += 1 }
            if !set.isDisjoint(with: SidebarStatus.needsMe) { needsMe += 1 }
        }
        if unreadInbox > 0 { byStatus[.unread, default: 0] += unreadInbox }
    }
}

extension ReviewHub {
    /// Every sidebar item's statuses, by review.
    func sidebarStatuses(
        _ sidebar: SidebarGrouping, quickActions: QuickActionRunner, snoozed: Set<ReviewTarget> = [],
        unread: Set<ReviewTarget> = []
    ) -> [ReviewTarget: Set<SidebarStatus>] {
        var result: [ReviewTarget: Set<SidebarStatus>] = [:]
        for item in sidebar.groups.flatMap(\.items) + sidebar.loose {
            result[item.target] = SidebarStatus.of(
                item, review: status(for: item.target), quickActionRunning: quickActions.activeRun(for: item.target) != nil,
                snoozed: snoozed.contains(item.target), unread: unread.contains(item.target))
        }
        return result
    }
}

/// The bottom of the sidebar, a glass capsule the rows scroll under: All, Needs Me or Unread, and a button whose popover
/// picks statuses, which shows their icons.
struct SidebarFilterBar: View {
    @Binding var filter: SidebarFilter
    let counts: SidebarStatusCounts
    @State private var showsPopover = DebugUI.showsFilterPopover

    var body: some View {
        HStack(spacing: 8) {
            PresetControl(selection: presetBinding)
                .fixedSize()
            Spacer(minLength: 0)
            Button {
                showsPopover.toggle()
            } label: {
                filterLabel
            }
            .buttonStyle(.plain)
            .help("Filter by status")
            .popover(isPresented: $showsPopover, arrowEdge: .top) {
                SidebarFilterPopover(filter: $filter, counts: counts)
            }
        }
        .padding(.leading, 4)
        .padding(.trailing, 8)
        .padding(.vertical, 4)
        .glassEffect(.regular, in: .capsule)
        .padding(8)
    }

    private var isCustom: Bool { filter.isActive && !filter.isNeedsMe && !filter.isUnread }

    /// Nil, so neither segment is on, while a custom set of statuses filters.
    private var presetBinding: Binding<FilterPreset?> {
        Binding(get: {
            if !filter.isActive { return .all }
            if filter.isNeedsMe { return .needsMe }
            return filter.isUnread ? .unread : nil
        }, set: { preset in
            if let preset { filter = preset.filter }
        })
    }

    /// The filter icon, or with a custom set the chosen statuses' icons in a tinted capsule.
    @ViewBuilder private var filterLabel: some View {
        if isCustom {
            let chosen = SidebarStatus.allCases.filter(filter.statuses.contains)
            let shown = chosen.count > 3 ? 2 : chosen.count
            HStack(spacing: 3) {
                ForEach(chosen.prefix(shown), id: \.self) { status in
                    let glyph = Glyph(status: status)
                    Image(systemName: glyph.symbol).foregroundStyle(glyph.color)
                }
                if chosen.count > shown {
                    Text("+\(chosen.count - shown)")
                        .font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                }
            }
            .font(.callout)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.accentColor.opacity(0.18), in: .rect(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor.opacity(0.6)))
            .contentShape(.rect(cornerRadius: 6))
            .help("Filtered by \(chosen.map(\.title).joined(separator: ", "))")
        } else {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.title3)
                .foregroundStyle(.secondary)
                .contentShape(.rect)
        }
    }
}

enum FilterPreset: Int, CaseIterable {
    case all, needsMe, unread

    var title: String {
        switch self {
        case .all: "All"
        case .needsMe: "Needs Me"
        case .unread: "Unread"
        }
    }

    var help: String {
        switch self {
        case .all: "Show everything"
        case .needsMe: "Needs Me: reviews to do and PRs waiting on you (⌥⌘F)"
        case .unread: "Unread: notifications and PRs with unread notifications (⌥⌘U)"
        }
    }

    var filter: SidebarFilter {
        switch self {
        case .all: SidebarFilter()
        case .needsMe: SidebarFilter(statuses: SidebarStatus.needsMe)
        case .unread: SidebarFilter(statuses: [.unread])
        }
    }
}

/// The presets as a native segmented control, which unlike a SwiftUI picker can show no segment selected.
private struct PresetControl: NSViewRepresentable {
    @Binding var selection: FilterPreset?

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(
            labels: FilterPreset.allCases.map(\.title), trackingMode: .selectOne, target: context.coordinator,
            action: #selector(Coordinator.changed(_:)))
        control.segmentStyle = .automatic
        for preset in FilterPreset.allCases { control.setToolTip(preset.help, forSegment: preset.rawValue) }
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.selection = $selection
        control.selectedSegment = selection?.rawValue ?? -1
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(selection: $selection)
    }

    @MainActor
    final class Coordinator: NSObject {
        var selection: Binding<FilterPreset?>

        init(selection: Binding<FilterPreset?>) {
            self.selection = selection
        }

        @objc func changed(_ control: NSSegmentedControl) {
            selection.wrappedValue = FilterPreset(rawValue: control.selectedSegment)
        }
    }
}

/// The statuses as toggle chips with counts, grouped by whose move it is.
struct SidebarFilterPopover: View {
    @Binding var filter: SidebarFilter
    let counts: SidebarStatusCounts

    private static let clusters: [(title: String, statuses: [SidebarStatus])] = [
        ("You", [.unread, .notReviewed, .newCommits, .ciFailing, .changesRequested, .myTurn, .readyToMerge]),
        ("Claude", [.waitingOnClaude, .quickActionRunning]),
        ("Others", [.draft, .awaitingReview, .handled, .snoozed]),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Filter by Status").font(.headline)
                Spacer()
                Button("Clear") { filter = SidebarFilter() }
                    .controlSize(.small)
                    .disabled(!filter.isActive)
            }
            ForEach(Self.clusters, id: \.title) { cluster in
                VStack(alignment: .leading, spacing: 6) {
                    Text(cluster.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    FlowLayout(spacing: 6) {
                        ForEach(cluster.statuses, id: \.self) { status in
                            StatusChip(status: status, count: counts.byStatus[status] ?? 0, isOn: binding(for: status))
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 330)
    }

    private func binding(for status: SidebarStatus) -> Binding<Bool> {
        Binding(get: { filter.statuses.contains(status) }, set: { isOn in
            if isOn { filter.statuses.insert(status) } else { filter.statuses.remove(status) }
        })
    }
}

/// A status token: its row glyph, title and count; tinted when on.
private struct StatusChip: View {
    let status: SidebarStatus
    let count: Int
    @Binding var isOn: Bool
    @State private var isHovered = false

    var body: some View {
        let glyph = Glyph(status: status)
        Button {
            isOn.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: glyph.symbol).foregroundStyle(glyph.color)
                Text(status.title)
                Text("\(count)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .opacity(count == 0 && !isOn ? 0.5 : 1)
            .background(fill, in: .rect(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor.opacity(isOn ? 0.9 : 0)))
            .contentShape(.rect(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private var fill: Color {
        if isOn { return Color.accentColor.opacity(0.2) }
        return Color.primary.opacity(isHovered ? 0.11 : 0.06)
    }
}

/// Lays its views out left to right, wrapping onto a new line when the next one doesn't fit.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let arrangement = arrange(subviews, width: bounds.width)
        for (subview, origin) in zip(subviews, arrangement.origins) {
            subview.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: .unspecified)
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> (origins: [CGPoint], size: CGSize) {
        var origins: [CGPoint] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width {
                x = 0
                y += lineHeight + spacing
                lineHeight = 0
            }
            origins.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return (origins, CGSize(width: widest, height: y + lineHeight))
    }
}
