import LGTMSync
import SwiftUI

/// A review: the Mac's page for its diff and conversation, the actions the Mac allows, and what was queued here.
struct ReviewScreen: View {
    @Environment(PhoneModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let key: String
    @State private var session: ReviewSession
    /// The inbox thread Done moves on to, rendered ahead so its page slides in with its content.
    @State private var upcoming: ReviewSession?
    @State private var composing = false
    @State private var messaging = false
    @State private var confirmingApprove = false
    @State private var confirmingAutoMerge = false
    @State private var confirmingDeploy = false
    @State private var confirmingPublish = false
    @State private var confirmingDiscard = false
    @State private var choosingReviewers = false
    @State private var inboxOrder: [String]

    init(key: String, model: PhoneModel, inboxOrder: [String]) {
        _inboxOrder = State(initialValue: inboxOrder)
        self.key = key
        _session = State(initialValue: ReviewSession(key: key, model: model))
    }

    var body: some View {
        // The bars stay put while Done slides the next thread's page up from below, where the list had it.
        ZStack { page.id(session.key).transition(.push(from: .bottom)) }
            .navigationTitle(session.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .task(id: session.key) { await session.load() }
            .task(id: upcomingKey) { await prepareUpcoming() }
            .onChange(of: session.version) { Task { await session.load() } }
            // The stack keeps this screen when its path changes under it, as a notification opening another review does.
            .onChange(of: key) { if key != session.key { show(key) } }
            .sheet(isPresented: $composing) {
                SendReviewSheet(count: session.pendingComments.count, canSendToGitHub: session.item?.can.sendToGitHub == true) {
                    session.sendReview(overall: $0, toGitHub: $1)
                }
            }
            .sheet(isPresented: $messaging) { MessageSheet(session: session) }
            .sheet(isPresented: $choosingReviewers) { ReviewersSheet(session: session) }
            // The page asks too; these serve it only when the bar has no button for the dialog to point at.
            .modifier(MergeDialog(session: session, isPresented: unanchored($session.confirmingMerge, while: !can.merge)))
            .modifier(SnoozeDialog(session: session, isPresented: unanchored($session.choosingSnooze, while: !barIcons.contains(.snooze))))
    }

    private func show(_ key: String) {
        let next = ReviewSession(key: key, model: model)
        // A message being written on a trial goes on, on the PR it was published as.
        if model.index?.published(from: session.key)?.key == key { next.message = session.message }
        session = next
    }

    private var page: some View {
        ReviewWebView(page: session.page)
            .ignoresSafeArea(edges: .bottom)
            .overlay {
                if session.review == nil {
                    if let error = session.loadError {
                        ContentUnavailableView("Not on the Phone", systemImage: "iphone.slash", description: Text(error))
                    } else {
                        ProgressView()
                    }
                }
            }
            .safeAreaInset(edge: .top) {
                VStack(spacing: 0) {
                    UnreadReasons(item: session.unreadItem, entry: session.unreadEntry)
                    if session.pane == "changes", session.showsSinceLastReview { SinceLastReviewLabel() }
                }
            }
            .safeAreaInset(edge: .bottom) { bottomBar }
    }

    private var can: RemoteIndex.Abilities { session.item?.can ?? RemoteIndex.Abilities() }

    /// `flag` while `condition` holds, so a dialog anchored on a bar button and this fallback never both show.
    private func unanchored(_ flag: Binding<Bool>, while condition: Bool) -> Binding<Bool> {
        Binding(get: { condition && flag.wrappedValue }, set: { flag.wrappedValue = $0 })
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if session.hasConversation && session.hasChanges {
            ToolbarItem(placement: .principal) {
                Picker("View", selection: $session.pane) {
                    Text("Conversation").tag("conversation")
                    Text("Changes").tag("changes")
                }
                .pickerStyle(.segmented)
                .fixedSize()
            }
        }
        if hasMenu { ToolbarItem(placement: .primaryAction) { actionsMenu } }
        actionBar
    }

    /// The bar's icons, the last ones first to go in the menu.
    private enum BarIcon: CaseIterable {
        case done, thread, reviewer, snooze, message
    }

    private func has(_ icon: BarIcon) -> Bool {
        switch icon {
        case .done: model.index?.inboxEntry(reviewKey: session.key) != nil || can.handled != nil || can.myTurn == true
        case .thread: threadURL != nil
        // On someone else's PR the bar is for reviewing it; Reviewers stays in the menu.
        case .reviewer: session.needsReviewer && !can.approve
        case .snooze: session.item != nil
        case .message: session.canMessageClaude
        }
    }

    /// Those that fit beside the titled buttons on a 390 pt screen; with more, the bar would hide Merge in its overflow, as it
    /// still does when Deploy, Approve and Merge all show.
    private var barIcons: Set<BarIcon> {
        let titled = [can.deploy, can.publish, can.approve, can.merge].count { $0 }
        let room = titled == 0 ? 5 : titled == 1 ? 4 : 2
        return Set(BarIcon.allCases.filter(has).prefix(room))
    }

    private func isInMenu(_ icon: BarIcon) -> Bool { has(icon) && !barIcons.contains(icon) }

    /// The everyday actions, at thumb's reach; the rest stay in the menu.
    @ToolbarContentBuilder private var actionBar: some ToolbarContent {
        if let entry = model.index?.inboxEntry(reviewKey: session.key) {
            ToolbarItem(placement: .bottomBar) {
                Button("Done", systemImage: "checkmark") { markDone(entry) }
            }
        } else if let handled = can.handled {
            ToolbarItem(placement: .bottomBar) {
                Button(handled ? "Unmark as Handled" : "Mark as Handled", systemImage: handled ? "checkmark.seal.fill" : "checkmark.seal") {
                    session.queue(.setHandled(!handled))
                }
            }
        } else if can.myTurn == true {
            ToolbarItem(placement: .bottomBar) {
                Button("Unmark as My Turn", systemImage: "hand.raised.slash") { session.queue(.setMyTurn(false)) }
            }
        }
        if let threadURL {
            ToolbarItem(placement: .bottomBar) {
                Link(destination: threadURL) { Text("T3").font(.system(.body, design: .rounded, weight: .semibold)) }
                    .accessibilityLabel("Open in T3")
            }
        }
        if barIcons.contains(.snooze), session.item?.isSnoozed == true {
            ToolbarItem(placement: .bottomBar) { Button("Unsnooze", systemImage: "bell") { session.queue(.unsnooze) } }
        } else if barIcons.contains(.snooze) {
            ToolbarItem(placement: .bottomBar) {
                Button("Snooze", systemImage: "moon.zzz") { session.choosingSnooze = true }
                    .modifier(SnoozeDialog(session: session, isPresented: $session.choosingSnooze))
            }
        }
        if barIcons.contains(.message) {
            ToolbarItem(placement: .bottomBar) {
                Button("Message Claude", systemImage: "text.bubble") { messaging = true }
            }
        }
        if barIcons.contains(.reviewer) {
            ToolbarItem(placement: .bottomBar) {
                Button("No Reviewer", systemImage: "person.crop.circle.badge.exclamationmark") { choosingReviewers = true }
                    .tint(.orange)
                    .accessibilityHint("Picks who to ask for a review")
            }
        }
        ToolbarSpacer(.flexible, placement: .bottomBar)
        if can.deploy {
            ToolbarItem(placement: .bottomBar) {
                Button("Deploy") { confirmingDeploy = true }
                    .confirmationDialog("Deploy \(session.title)?", isPresented: $confirmingDeploy, titleVisibility: .visible) {
                        Button("Deploy") { session.queue(.quickAction("deploy")) }
                    } message: {
                        Text("Claude deploys this branch from the Mac and follows the rollout, only if the branch hasn't moved since this copy.")
                    }
            }
        }
        if can.publish {
            ToolbarItem(placement: .bottomBar) {
                Button("Publish") { confirmingPublish = true }
                    .buttonStyle(.borderedProminent)
                    .confirmationDialog("Publish \(session.title)?", isPresented: $confirmingPublish, titleVisibility: .visible) {
                        Button("Publish") { session.queue(.publish) }
                        if model.publishFailed(on: session.key) {
                            Button("Publish As Is") { session.queue(.publishAsIs) }
                        }
                    } message: {
                        Text(publishExplanation)
                    }
            }
        }
        if can.approve {
            ToolbarItem(placement: .bottomBar) {
                Group {
                    if can.merge {
                        Button("Approve") { confirmingApprove = true }
                    } else {
                        Button("Approve") { confirmingApprove = true }.buttonStyle(.borderedProminent)
                    }
                }
                .confirmationDialog("Approve \(session.title)?", isPresented: $confirmingApprove, titleVisibility: .visible) {
                    Button("Approve") { session.queue(.approve(body: "")) }
                } message: {
                    Text("The approval is pinned to the commit shown here.")
                }
            }
        }
        if can.merge {
            ToolbarItem(placement: .bottomBar) {
                Button("Merge") { session.confirmingMerge = true }
                    .buttonStyle(.borderedProminent)
                    .modifier(MergeDialog(session: session, isPresented: $session.confirmingMerge))
            }
        }
    }

    private var publishExplanation: String {
        let what = if case .trial = session.item?.target {
            "Claude removes internal references, then the Mac pushes this branch and opens a pull request"
        } else {
            "Claude removes internal references, then the Mac marks this draft ready for review"
        }
        let stack = session.item.flatMap { model.index?.isStackedWithPullRequest($0) } == true ? " It joins its stack on GitHub." : ""
        return "\(what), only if the branch hasn't moved since this copy.\(stack)"
    }

    /// The next inbox thread the list shows that opens here.
    private func nextKey(after entry: RemoteIndex.InboxEntry) -> String? {
        // Opening marks the thread read. Keep its original place even when read threads fold away.
        let threads = Dictionary((model.index?.inbox ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return inboxOrder.drop { $0 != entry.id }.dropFirst().lazy.compactMap { threads[$0]?.reviewKey }
            .first { $0 != session.key }
    }

    /// Nil until this review shows, so preparing the next one never delays it.
    private var upcomingKey: String? {
        guard session.review != nil, let entry = model.index?.inboxEntry(reviewKey: session.key) else { return nil }
        return nextKey(after: entry)
    }

    private func prepareUpcoming() async {
        guard let key = upcomingKey else { return }
        let next = ReviewSession(key: key, model: model)
        upcoming = next
        await next.prepare(size: session.page.webView.frame.size)
    }

    /// Like Mail: on to the next inbox thread, or back to the list after the last.
    private func markDone(_ entry: RemoteIndex.InboxEntry) {
        if let key = nextKey(after: entry), !model.path.isEmpty {
            let next = if let upcoming, upcoming.key == key { upcoming } else { ReviewSession(key: key, model: model) }
            next.noteUnread()
            upcoming = nil
            withAnimation(.smooth) {
                model.markDone(entry)
                session = next
            }
            model.path[model.path.count - 1] = key
        } else {
            withAnimation { model.markDone(entry) }
            dismiss()
        }
    }

    private var githubURL: URL? { session.item?.url ?? model.index?.inboxEntry(reviewKey: session.key)?.url }

    private var hasMenu: Bool {
        isInMenu(.message) || isInMenu(.snooze) || can.myTurn != nil || session.reviewers != nil || (can.merge && can.autoMerge)
            || !can.quickActions.isEmpty || can.discard || githubURL != nil || togglesSinceLastReview || (session.thread != nil && session.actionThread != nil)
    }

    private var togglesSinceLastReview: Bool { session.pane == "changes" && session.canToggleSinceLastReview }

    private var actionsMenu: some View {
        Menu("Actions", systemImage: "ellipsis.circle") {
            if togglesSinceLastReview {
                Section {
                    Toggle("Since Last Review", systemImage: "plus.forwardslash.minus", isOn: $session.showsSinceLastReview)
                }
            }
            // The bar's T3 button opens the review's own thread, so its quick action's goes here.
            if session.thread != nil, let thread = session.actionThread, let url = thread.thread.phoneURL {
                Link(destination: url) { Label("Open \(thread.action) in T3", systemImage: "bolt") }
            }
            if isInMenu(.message) { Button("Message Claude", systemImage: "text.bubble") { messaging = true } }
            if isInMenu(.snooze) {
                if session.item?.isSnoozed == true {
                    Button("Unsnooze", systemImage: "bell") { session.queue(.unsnooze) }
                } else {
                    Button("Snooze…", systemImage: "moon.zzz") { session.choosingSnooze = true }
                }
            }
            if let myTurn = can.myTurn {
                Button(myTurn ? "Unmark as My Turn" : "Mark as My Turn", systemImage: myTurn ? "hand.raised.slash" : "hand.raised") {
                    session.queue(.setMyTurn(!myTurn))
                }
            }
            if session.reviewers != nil { Button("Reviewers…", systemImage: "person.2") { choosingReviewers = true } }
            if can.merge && can.autoMerge { Button("Enable Auto-Merge…", systemImage: "clock.arrow.circlepath") { confirmingAutoMerge = true } }
            if !can.quickActions.isEmpty {
                Section("Quick Actions") {
                    ForEach(can.quickActions) { option in
                        Button(option.title) { session.queue(.quickAction(option.id)) }
                    }
                }
            }
            if let url = githubURL {
                Section { Link(destination: url) { Label("Open on GitHub", systemImage: "safari") } }
            }
            if can.discard {
                Section { Button("Discard…", systemImage: "trash", role: .destructive) { confirmingDiscard = true } }
            }
        }
        .modifier(DiscardDialog(key: session.key, title: session.title, isPresented: $confirmingDiscard) { dismiss() })
        .confirmationDialog("Enable auto-merge?", isPresented: $confirmingAutoMerge, titleVisibility: .visible) {
            Button("Enable Auto-Merge") { session.queue(.merge(auto: true)) }
        }
    }

    /// The link the bar's T3 button opens in the T3 Code app: the review's own thread, else its quick action's.
    private var threadURL: URL? { (session.thread ?? session.actionThread?.thread)?.phoneURL }

    /// What was queued here lately, and Send while comments wait, as a card floating over the page above the bar.
    private var bottomBar: some View {
        // Ticks so a finished action leaves the card once it is no longer recent.
        TimelineView(.periodic(from: .now, by: 15)) { context in
            let recent = Array(model.actions(for: session.key).filter { Self.isRecent($0, at: context.date) }.prefix(2))
            if !recent.isEmpty || !session.pendingComments.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    if !recent.isEmpty {
                        Button {
                            model.showsActivity = true
                        } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(recent) { ActionRow(action: $0, showsReview: false) }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Shows every queued action")
                    }
                    if !session.pendingComments.isEmpty {
                        Button {
                            composing = true
                        } label: {
                            Label(sendTitle, systemImage: "paperplane.fill").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent)
                    }
                }
                .padding(14)
                .glassEffect(.regular, in: .rect(cornerRadius: 22))
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }
        }
    }

    /// Waiting on the Mac, or finished in the last two minutes.
    private static func isRecent(_ action: QueuedAction, at now: Date) -> Bool {
        !action.state.isFinished || now.timeIntervalSince(action.updatedAt) < 120
    }

    private var sendTitle: String {
        let count = session.pendingComments.count
        return count == 1 ? "Send 1 Comment" : "Send \(count) Comments"
    }
}

/// Confirms a merge; on the Merge button, so on iOS 27 its popover points at it.
struct MergeDialog: ViewModifier {
    let session: ReviewSession
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content.confirmationDialog("Merge \(session.title)?", isPresented: $isPresented, titleVisibility: .visible) {
            Button("Merge") { session.queue(.merge(auto: false)) }
        } message: {
            Text("The Mac merges it with the repo's settings, only if the branch hasn't moved since this copy.")
        }
    }
}

/// Confirms discarding a trial: the Mac's Discard sheet, its branch and worktree boxes as two buttons.
struct DiscardDialog: ViewModifier {
    @Environment(PhoneModel.self) private var model
    let key: String
    let title: String
    @Binding var isPresented: Bool
    var onDiscard: () -> Void = {}

    func body(content: Content) -> some View {
        content.confirmationDialog("Discard \(title)?", isPresented: $isPresented, titleVisibility: .visible) {
            Button("Delete Branch and Worktree", role: .destructive) { discard(deletingBranch: true) }
            Button("Keep Branch and Worktree") { discard(deletingBranch: false) }
        } message: {
            Text("Either way it leaves LGTM, with your unsent comments. The branch is deleted only if it hasn't moved since this copy.")
        }
    }

    private func discard(deletingBranch: Bool) {
        withAnimation { model.discard(key, title: title, deletingBranch: deletingBranch) }
        onDiscard()
    }
}

struct SnoozeDialog: ViewModifier {
    let session: ReviewSession
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content.confirmationDialog("Snooze until…", isPresented: $isPresented, titleVisibility: .visible) {
            ForEach(SnoozePreset.allCases) { preset in
                Button(preset.title(from: .now)) { session.queue(.snooze(until: preset.date(from: .now))) }
            }
        }
    }
}

/// Says that the diff leaves out what the user already reviewed.
struct SinceLastReviewLabel: View {
    var body: some View {
        Label("Only changes since your last review", systemImage: "plus.forwardslash.minus")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.bar)
    }
}

/// Why the review was unread when it opened, since opening it clears the list's dot and labels.
struct UnreadReasons: View {
    let item: RemoteIndex.Item?
    let entry: RemoteIndex.InboxEntry?

    var body: some View {
        let replies = max(item?.unreadReplies ?? 0, entry?.unreadReplies ?? 0)
        let fromSnooze = item?.backFromSnooze == true
        let status = item?.isUnread == true && notifications.isEmpty && replies == 0 && !fromSnooze ? item?.status : nil
        if !notifications.isEmpty || replies > 0 || fromSnooze || status != nil {
            HStack(spacing: 12) {
                NotificationsLabel(reasons: notifications, showsAll: true)
                UnreadRepliesLabel(count: replies)
                if fromSnooze { BackFromSnoozeLabel() }
                if let status { Label(status, systemImage: "circle.fill").labelStyle(.tight).foregroundStyle(.tint) }
                Spacer(minLength: 0)
            }
            .font(.subheadline)
            .lineLimit(2)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }

    /// The row's unread notifications, or the inbox thread's reason while it is unread.
    private var notifications: [String] {
        if let item, !item.notifications.isEmpty { return item.notifications }
        if item?.notified == true { return ["New notification"] }
        if let entry, entry.unread { return [entry.reason ?? "New notification"] }
        return []
    }
}

/// A message to Claude about the review, on no line and with none of the pending comments.
struct MessageSheet: View {
    @Bindable var session: ReviewSession
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Ask a question or request a change", text: $session.message, axis: .vertical)
                        .lineLimit(5...12)
                        .focused($isFocused)
                } footer: {
                    Text("The Mac delivers it to this branch's Claude session, or starts one.")
                }
            }
            .navigationTitle("Message Claude")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") {
                        session.sendMessage()
                        dismiss()
                    }
                    .disabled(session.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear { isFocused = true }
        }
        .presentationDetents([.medium, .large])
    }
}

/// The pending comments' destination and an overall note.
struct SendReviewSheet: View {
    let count: Int
    let canSendToGitHub: Bool
    let send: (String, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var overall = ""
    @State private var toGitHub = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Overall comment", text: $overall, axis: .vertical)
                        .lineLimit(3...8)
                } footer: {
                    Text(count == 1 ? "1 comment goes with it." : "\(count) comments go with it.")
                }
                if canSendToGitHub {
                    Picker("Send to", selection: $toGitHub) {
                        Text("Claude").tag(false)
                        Text("GitHub").tag(true)
                    }
                    .pickerStyle(.segmented)
                }
            }
            .navigationTitle("Send Review")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") {
                        send(overall, toGitHub)
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }
}
