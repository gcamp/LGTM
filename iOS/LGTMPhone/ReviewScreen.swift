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
    @State private var choosingReviewers = false
    @State private var shownThread: ShownThread?
    @State private var inboxOrder: [String]

    /// A thread the sheet shows, and what it is called there.
    private struct ShownThread: Identifiable {
        var title: String
        var thread: T3Thread
        var origin: URL
        var id: T3Thread { thread }
    }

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
            .onChange(of: key) { if key != session.key { session = ReviewSession(key: key, model: model) } }
            .sheet(isPresented: $composing) {
                SendReviewSheet(count: session.pendingComments.count, canSendToGitHub: session.item?.can.sendToGitHub == true) {
                    session.sendReview(overall: $0, toGitHub: $1)
                }
            }
            .sheet(isPresented: $messaging) { MessageSheet(session: session) }
            .sheet(item: $shownThread) { T3ThreadSheet(title: $0.title, thread: $0.thread, origin: $0.origin) }
            .sheet(isPresented: $choosingReviewers) { ReviewersSheet(session: session) }
            // The page asks too; these serve it only when the bar has no button for the dialog to point at.
            .modifier(MergeDialog(session: session, isPresented: unanchored($session.confirmingMerge, while: !can.merge)))
            .modifier(SnoozeDialog(session: session, isPresented: unanchored($session.choosingSnooze, while: session.item == nil)))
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
            .safeAreaInset(edge: .top) { UnreadReasons(item: session.unreadItem, entry: session.unreadEntry) }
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

    /// With all three of these, Message Claude goes in the menu, or the bar would hide Merge in its overflow.
    private var barIsFull: Bool { can.deploy && can.approve && can.merge }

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
        }
        if session.item?.isSnoozed == true {
            ToolbarItem(placement: .bottomBar) { Button("Unsnooze", systemImage: "bell") { session.queue(.unsnooze) } }
        } else if session.item != nil {
            ToolbarItem(placement: .bottomBar) {
                Button("Snooze", systemImage: "moon.zzz") { session.choosingSnooze = true }
                    .modifier(SnoozeDialog(session: session, isPresented: $session.choosingSnooze))
            }
        }
        if session.canMessageClaude && !barIsFull {
            ToolbarItem(placement: .bottomBar) {
                Button("Message Claude", systemImage: "text.bubble") { messaging = true }
            }
        }
        // On someone else's PR the bar is for reviewing it; Reviewers stays in the menu.
        if session.needsReviewer && !can.approve {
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
        (session.canMessageClaude && barIsFull) || session.reviewers != nil || (can.merge && can.autoMerge)
            || !can.quickActions.isEmpty || githubURL != nil || session.thread != nil || session.actionThread != nil
    }

    private var actionsMenu: some View {
        Menu("Actions", systemImage: "ellipsis.circle") {
            // Not in the bar: beside the view picker it would overlap on a 390 pt screen.
            threadItems
            if session.canMessageClaude && barIsFull { Button("Message Claude", systemImage: "text.bubble") { messaging = true } }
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
        }
        .confirmationDialog("Enable auto-merge?", isPresented: $confirmingAutoMerge, titleVisibility: .visible) {
            Button("Enable Auto-Merge") { session.queue(.merge(auto: true)) }
        }
    }

    /// The review's T3 threads: live in a sheet when the phone reaches the Mac's T3, else in the T3 Code app.
    private var threadItems: some View {
        Section {
            if let origin = model.index?.t3Origin {
                if let thread = session.thread {
                    Button("Show T3 Thread", systemImage: "text.bubble") {
                        shownThread = ShownThread(title: "Thread", thread: thread, origin: origin)
                    }
                }
                if let thread = session.actionThread {
                    Button("Show \(thread.action) Thread", systemImage: "bolt") {
                        shownThread = ShownThread(title: thread.action, thread: thread.thread, origin: origin)
                    }
                }
            } else {
                if let url = session.thread?.phoneURL {
                    Link(destination: url) { Label("Open in T3", systemImage: "arrow.up.forward.app") }
                }
                if let thread = session.actionThread, let url = thread.thread.phoneURL {
                    Link(destination: url) { Label("Open \(thread.action) in T3", systemImage: "bolt") }
                }
            }
        }
    }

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
