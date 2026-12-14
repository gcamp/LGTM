import SwiftUI

/// An opened inbox thread: a toolbar above LGTM's rendering of it, or its GitHub page.
struct InboxPane: View {
    @Environment(InboxPoller.self) private var inbox
    @Environment(ReviewHub.self) private var hub
    @AppStorage(Preferences.inboxViewModeKey) private var preferredMode = InboxViewMode.native
    let item: InboxItem
    let window: MainWindowState

    var body: some View {
        let mode = window.inboxMode(for: item.id, preferred: preferredMode)
        VStack(spacing: 0) {
            toolbar(mode)
            Divider()
            if mode == .web {
                GitHubWebView(browser: window.inboxBrowser)
                    .findable(window.inboxBrowser.webView, finder: window.finder)
            } else if let review {
                ReviewDetail(model: review, window: window, inboxItem: item)
            } else {
                InboxNativeView(item: item, window: window)
            }
        }
        // The page loads only when shown, so native mode never touches github.com.
        .onChange(of: mode == .web ? item.id : nil, initial: true) { _, id in
            if id != nil { window.loadPage(of: item, at: inbox.pageURL(for: item)) }
        }
        .toolbar {
            if mode == .native && InboxSubject(item) != .summary && review == nil {
                ToolbarItem(placement: .primaryAction) {
                    Button(window.showsInspector ? "Hide Summary" : "Show Summary", systemImage: "sidebar.trailing") {
                        window.showsInspector.toggle()
                    }
                    .help("Show or hide the inspector (⌥⌘0)")
                }
            }
        }
    }

    /// A PR opens as a review: its conversation, its changes, and comments for Claude or GitHub.
    private var review: ReviewModel? {
        InboxSubject(item).reviewTarget.map(hub.model(for:))
    }

    private func toolbar(_ mode: InboxViewMode) -> some View {
        HStack(spacing: 10) {
            if mode == .web {
                BrowserNavigation(browser: window.inboxBrowser)
            } else {
                InboxReloadButton(item: item, window: window, review: review)
            }
            GlyphImage(item.glyph.symbol)
                .foregroundStyle(item.glyph.color)
                .padding(.leading, 4)
            Text(item.title)
                .font(.title3.weight(.semibold))
                .lineLimit(1)
                .help(item.title)
            Text(item.location)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
            if item.doneOnGitHub {
                Label("Done on GitHub", systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            Spacer(minLength: 8)
            Picker("Show", selection: modeBinding(mode)) {
                Label(InboxSubject(item).title, systemImage: "text.bubble").tag(InboxViewMode.native)
                Label("GitHub", systemImage: "globe").tag(InboxViewMode.web)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("Show the thread in \(AppName.display) or as its GitHub page (⌥⌘G)")
            Button("Open in Browser", systemImage: "safari") { inbox.openInBrowser(item, at: window.browserURL(for: item)) }
                .labelStyle(.iconOnly)
                .help("Open in Browser (⇧⌘O)")
            subscriptionButton
                .labelStyle(.iconOnly)
            Button("Mark as Done", systemImage: "checkmark") { inbox.markDone([item]) }
                .fixedSize()
                .help("Mark as Done (⇧⌘D)")
        }
        .controlSize(.large)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    /// GitHub's Unsubscribe: muted until the user comments or is mentioned again.
    @ViewBuilder private var subscriptionButton: some View {
        let threads = window.inboxThreads
        if threads.unsubscribed.contains(item.id) {
            Button("Subscribe", systemImage: "bell") { Task { await threads.setSubscribed(true, item, inbox: inbox) } }
                .help("Get notified about this thread again")
        } else {
            Button("Unsubscribe", systemImage: "bell.slash") { Task { await threads.setSubscribed(false, item, inbox: inbox) } }
                .help("Stop notifications for this thread until you comment or are mentioned")
        }
    }

    private func modeBinding(_ mode: InboxViewMode) -> Binding<InboxViewMode> {
        Binding(get: { mode }, set: { window.setInboxMode($0) })
    }
}

/// Native mode's stand-in for the browser's reload: fetches the conversation again, or a PR's diff on Changes.
private struct InboxReloadButton: View {
    let item: InboxItem
    let window: MainWindowState
    let review: ReviewModel?

    var body: some View {
        let subject = InboxSubject(item)
        let threads = window.inboxThreads
        Group {
            if subject == .summary {
                EmptyView()
            } else if threads.isLoading(subject) || review?.isLoading == true {
                ProgressView().controlSize(.small).frame(width: 26)
            } else {
                Button("Reload", systemImage: "arrow.clockwise") { reload(subject) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .frame(width: 26)
                    .help(review.map { window.pane(for: $0) == .changes } == true ? "Reload the diff" : "Reload the conversation")
            }
        }
    }

    private func reload(_ subject: InboxSubject) {
        if let review { return window.reload(review) }
        Task { await window.inboxThreads.load(subject) }
    }
}
