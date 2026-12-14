import SwiftUI

/// An opened inbox thread: a toolbar above LGTM's rendering of it; its GitHub page is a click away in the browser.
struct InboxPane: View {
    @Environment(InboxPoller.self) private var inbox
    @Environment(ReviewHub.self) private var hub
    let item: InboxItem
    let window: MainWindowState

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if let review {
                ReviewDetail(model: review, window: window, inboxItem: item)
            } else {
                InboxNativeView(item: item, window: window)
            }
        }
        .toolbar {
            if InboxSubject(item) != .summary && review == nil {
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

    private var toolbar: some View {
        HStack(spacing: 10) {
            InboxReloadButton(item: item, window: window, review: review)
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
            Button("Open in Browser", systemImage: "safari") { inbox.openInBrowser(item) }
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
