import SwiftUI

/// One line of GitHub's Activity panel: who did what, when. A push of several commits gives one line per commit.
struct ActivityEntry: Identifiable, Hashable {
    enum Tone { case plain, success, danger, done }

    var id: String
    var at: Date
    var actor: GitHubActor?
    var text: AttributedString
    var icon: Octicon
    var tone: Tone = .plain
    var url: String?

    /// Every entry, newest first.
    static func all(_ conversation: PRConversation) -> [ActivityEntry] {
        conversation.items.flatMap { entries(for: $0, in: conversation) }.sorted { $0.at > $1.at }
    }

    /// What happened after the viewer's latest review, as GitHub scopes the panel; everything when they never reviewed.
    static func recent(_ conversation: PRConversation) -> (since: String, entries: [ActivityEntry]) {
        let all = all(conversation)
        let reviewed = conversation.items
            .filter { $0.kind == .review && !$0.pending && $0.actor?.login == conversation.viewer }
            .map(\.at).max()
        guard let reviewed else { return ("since this pull request was created", all) }
        return ("since your last review", all.filter { $0.at > reviewed })
    }

    private static func entries(for item: TimelineItem, in conversation: PRConversation) -> [ActivityEntry] {
        let noun = conversation.isIssue ? "issue" : "pull request"
        let detail = item.detail ?? ""
        switch item.kind {
        case .review:
            let count = item.threads.reduce(0) { $0 + $1.comments.count }
            let comments = count == 0 ? "" : count == 1 ? " (1 comment)" : " (\(count) comments)"
            switch item.verdict {
            case "APPROVED": return single(item, AttributedString("approved these changes\(comments)"), .check, .success)
            case "CHANGES_REQUESTED": return single(item, AttributedString("requested changes\(comments)"), .fileDiff, .danger)
            default: return single(item, AttributedString("reviewed\(comments)"), .eye)
            }
        case .comment: return single(item, AttributedString("commented"), .comment)
        case .threadComments: return single(item, AttributedString(item.threads.count == 1 ? "replied on a thread" : "replied on \(item.threads.count) threads"), .comment)
        case .commits:
            return item.commits.map {
                ActivityEntry(id: item.id + $0.oid, at: $0.at, actor: item.actor, text: AttributedString($0.headline), icon: .gitCommit,
                              url: $0.url)
            }
        case .reviewRequested: return single(item, AttributedString("requested a review from ") + bold(detail), .eye)
        case .readyForReview: return single(item, AttributedString("marked this \(noun) as ready for review"), .eye)
        case .convertedToDraft: return single(item, AttributedString("marked this \(noun) as draft"), .gitPullRequestDraft)
        case .merged: return single(item, AttributedString(detail.isEmpty ? "merged this \(noun)" : "merged commit ") + code(detail), .gitMerge, .done)
        case .closed: return single(item, AttributedString("closed this \(noun)"), .gitPullRequestClosed, .danger)
        case .reopened: return single(item, AttributedString("reopened this \(noun)"), .gitPullRequest, .success)
        case .forcePushed: return single(item, AttributedString("force-pushed the branch") + (detail.isEmpty ? AttributedString() : AttributedString(" ") + code(detail)), .repoPush)
        case .labeled: return single(item, AttributedString("added the ") + bold(detail) + AttributedString(" label"), .tag)
        }
    }

    private static func single(_ item: TimelineItem, _ text: AttributedString, _ icon: Octicon, _ tone: Tone = .plain) -> [ActivityEntry] {
        [ActivityEntry(id: item.id, at: item.at, actor: item.actor, text: text, icon: icon, tone: tone, url: item.url)]
    }

    private static func bold(_ text: String) -> AttributedString {
        var string = AttributedString(text)
        string.inlinePresentationIntent = .stronglyEmphasized
        return string
    }

    private static func code(_ text: String) -> AttributedString {
        var string = AttributedString(text)
        string.inlinePresentationIntent = .code
        return string
    }
}

/// GitHub's Activity panel: what changed since the viewer's last review, and the whole history a click away.
struct ActivitySection: View {
    let conversation: PRConversation
    @State private var showsAll = false

    private static let shown = 5

    var body: some View {
        let recent = ActivityEntry.recent(conversation)
        InspectorSection(
            "Activity", detail: recent.since.prefix(1).uppercased() + recent.since.dropFirst(), headerAction: { showsAll = true }
        ) {
            if recent.entries.isEmpty {
                InspectorPlaceholder("No new activity")
            }
            ForEach(recent.entries.prefix(Self.shown)) { ActivityRow(entry: $0) }
        } accessory: {
            InspectorHeaderButton(title: "View All Activity", systemImage: "clock.arrow.circlepath") { showsAll = true }
                .popover(isPresented: $showsAll, arrowEdge: .leading) {
                    ActivityList(entries: ActivityEntry.all(conversation))
                }
        }
    }
}

/// The full history, newest first, as GitHub's "View all activity" panel lists it.
private struct ActivityList: View {
    let entries: [ActivityEntry]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Label("Activity", systemImage: "clock.arrow.circlepath").font(.headline).padding(12)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(entries) { ActivityRow(entry: $0) }
                }
                .padding(12)
            }
        }
        .frame(width: 420)
        .frame(maxHeight: 520)
    }
}

struct ActivityRow: View {
    let entry: ActivityEntry

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: InspectorMetrics.spacing) {
            if let actor = entry.actor {
                ReviewerAvatar(url: actor.avatarURL, isTeam: false, size: InspectorMetrics.icon)
                    .overlay(alignment: .bottomTrailing) { badge.offset(x: 4, y: 3) }
                    .alignmentGuide(.firstTextBaseline) { $0.height * 0.75 }
            } else {
                GlyphImage(entry.icon.symbol).foregroundStyle(color).frame(width: InspectorMetrics.icon)
            }
            Text(line).lineLimit(3).frame(maxWidth: .infinity, alignment: .leading)
            Text(Self.age(of: entry.at)).font(.caption).foregroundStyle(.secondary).fixedSize()
                .help(entry.at.formatted(date: .abbreviated, time: .shortened))
        }
        .font(.callout)
        .contentShape(Rectangle())
        .onTapGesture { if let url = entry.url.flatMap(URL.init(string:)) { NSWorkspace.shared.open(url) } }
        .help(entry.url == nil ? "" : "Open on GitHub")
    }

    /// GitHub's compact age: "12h", "3d".
    static func age(of date: Date, now: Date = .now) -> String {
        let elapsed = now.timeIntervalSince(date)
        guard elapsed >= 60 else { return "now" }
        return ageFormatter.string(from: elapsed) ?? ""
    }

    private static let ageFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.year, .month, .weekOfMonth, .day, .hour, .minute]
        formatter.unitsStyle = .abbreviated
        formatter.maximumUnitCount = 1
        return formatter
    }()

    /// The event's icon on the avatar's corner, as GitHub badges a review's verdict.
    private var badge: some View {
        GlyphImage(entry.icon.symbol)
            .font(.system(size: 8, weight: .bold))
            .foregroundStyle(color)
            .frame(width: 13, height: 13)
            .background(.background, in: .circle)
    }

    private var line: AttributedString {
        guard let actor = entry.actor else { return entry.text }
        var name = AttributedString(actor.login)
        name.inlinePresentationIntent = .stronglyEmphasized
        return name + " " + entry.text
    }

    private var color: Color {
        switch entry.tone {
        case .plain: .secondary
        case .success: .statusGreen
        case .danger: .red
        case .done: .purple
        }
    }
}
