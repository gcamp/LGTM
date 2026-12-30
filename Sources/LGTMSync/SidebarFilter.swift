@_exported import LGTMTypes

/// How the sidebar orders its items and projects.
public enum SidebarSort: String, CaseIterable, Sendable {
    case newest, priority

    public var title: String {
        switch self {
        case .newest: "Newest"
        case .priority: "Priority"
        }
    }
}

/// The sidebar's filter: any of the statuses and any of the priorities, where an empty set shows everything. Stored in
/// @AppStorage as comma-separated names, or a Needs Me preset's name so it keeps up as statuses join it.
public struct SidebarFilter: RawRepresentable, Equatable, Sendable {
    public static let storageKey = "sidebarFilter"
    private static let needsMeRawValue = "needsMe"
    private static let needsMeNowRawValue = "needsMeNow"
    private static let priorityPrefix = "priority:"
    public var statuses: Set<SidebarStatus> = []
    public var priorities: Set<TrialPriority> = []

    public init(statuses: Set<SidebarStatus> = [], priorities: Set<TrialPriority> = []) {
        self.statuses = statuses
        self.priorities = priorities
    }

    public init(rawValue: String) {
        let names = rawValue.split(separator: ",").map(String.init)
        statuses = Set(names.compactMap(SidebarStatus.init(rawValue:)))
        priorities = Set(names.filter { $0.hasPrefix(Self.priorityPrefix) }
            .compactMap { TrialPriority(rawValue: String($0.dropFirst(Self.priorityPrefix.count))) })
        // The preset was stored as its statuses before My Turn and Claude Replied joined it.
        if names.contains(Self.needsMeRawValue) || statuses == SidebarStatus.needsMe.subtracting([.myTurn, .claudeReplied]) {
            statuses = SidebarStatus.needsMe
        } else if names.contains(Self.needsMeNowRawValue) {
            statuses = SidebarStatus.needsMeNow
        }
    }

    public var rawValue: String {
        let names = isNeedsMe ? [Self.needsMeRawValue] : isNeedsMeNow ? [Self.needsMeNowRawValue] : chosenStatuses.map(\.rawValue)
        return (names + chosenPriorities.map { Self.priorityPrefix + $0.rawValue }).joined(separator: ",")
    }

    public var chosenStatuses: [SidebarStatus] { SidebarStatus.allCases.filter(statuses.contains) }
    public var chosenPriorities: [TrialPriority] { TrialPriority.allCases.filter(priorities.contains) }

    public var isActive: Bool { !statuses.isEmpty || !priorities.isEmpty }
    /// Choosing a status reveals waiting matches. Priority alone keeps them folded.
    public var revealsWaiting: Bool { !statuses.isEmpty }

    public var isNeedsMe: Bool { statuses == SidebarStatus.needsMe }
    public var isNeedsMeNow: Bool { statuses == SidebarStatus.needsMeNow }
    public var isUnread: Bool { statuses == [.unread] }
    /// Needs Me and Needs Me Now also list the projects with nothing left, to archive or give more work. They have no
    /// priority to match.
    public var showsDoneProjects: Bool { (isNeedsMe || isNeedsMeNow) && priorities.isEmpty }

    /// What no preset button shows as picked: priorities, and statuses unless they are a preset's.
    public var customChoices: [FilterChoice] {
        let isPreset = FilterPreset.allCases.contains { $0.filter.statuses == statuses }
        return (isPreset ? [] : chosenStatuses.map(FilterChoice.status)) + chosenPriorities.map(FilterChoice.priority)
    }

    public var summary: String {
        ([statusSummary] + chosenPriorities.map(\.title)).filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private var statusSummary: String {
        if isNeedsMe { return "Needs Me" }
        if isNeedsMeNow { return "Needs Me Now" }
        let titles = chosenStatuses.map(\.title)
        return titles.count <= 2 ? titles.joined(separator: ", ") : "\(titles.count) statuses"
    }

    /// Items without a priority, PRs among them, match no chosen one.
    public func matches(_ statuses: Set<SidebarStatus>, priority: TrialPriority? = nil) -> Bool {
        (self.statuses.isEmpty || !self.statuses.isDisjoint(with: statuses))
            && (priorities.isEmpty || priority.map(priorities.contains) ?? false)
    }
}

public enum FilterPreset: Int, CaseIterable, Sendable {
    case all, needsMe, needsMeNow, unread

    public var title: String {
        switch self {
        case .all: "All"
        case .needsMe: "Needs Me"
        case .needsMeNow: "Now"
        case .unread: "Unread"
        }
    }

    public var help: String {
        switch self {
        case .all: "Show everything"
        case .needsMe: "Needs Me: reviews to do, PRs waiting on you and projects with nothing left (⌥⌘F)"
        case .needsMeNow: "Needs Me Now: PRs approved, failing CI, with changes requested or no reviewer, or marked My Turn, and projects with nothing left"
        case .unread: "Unread: GitHub notifications and Claude replies (⌥⌘U)"
        }
    }

    public var filter: SidebarFilter {
        switch self {
        case .all: SidebarFilter()
        case .needsMe: SidebarFilter(statuses: SidebarStatus.needsMe)
        case .needsMeNow: SidebarFilter(statuses: SidebarStatus.needsMeNow)
        case .unread: SidebarFilter(statuses: [.unread])
        }
    }

    public func isSelected(in filter: SidebarFilter) -> Bool {
        self == .all ? !filter.isActive : filter.statuses == self.filter.statuses
    }

    /// Keeps the chosen priorities, except for All, which shows everything.
    public func apply(to filter: inout SidebarFilter) {
        if self == .all { filter = self.filter } else { filter.statuses = self.filter.statuses }
    }
}

/// One chip of the filter popover.
public enum FilterChoice: Hashable, Sendable {
    case status(SidebarStatus)
    case priority(TrialPriority)

    public var title: String {
        switch self {
        case .status(let status): status.title
        case .priority(let priority): priority.title
        }
    }
}
