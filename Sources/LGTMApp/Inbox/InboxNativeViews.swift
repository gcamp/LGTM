import SwiftUI

extension InboxSubjectKind {
    var label: String {
        switch self {
        case .pullRequest: "Pull request"
        case .issue: "Issue"
        case .release: "Release"
        case .discussion: "Discussion"
        case .commit: "Commit"
        case .checkSuite: "Workflow run"
        case .securityAlert: "Security alert"
        case .other: "Notification"
        }
    }

    /// For "LGTM doesn't show … yet".
    var pluralLabel: String {
        switch self {
        case .checkSuite: "workflow runs"
        case .other: "this kind of notification"
        default: label.lowercased() + "s"
        }
    }
}

/// Native mode: a PR's or issue's conversation in the Conversation view's page, or a summary card for the rest.
struct InboxNativeView: View {
    @Environment(InboxPoller.self) private var inbox
    @Environment(ReviewHub.self) private var hub
    let item: InboxItem
    let window: MainWindowState

    var body: some View {
        let subject = InboxSubject(item)
        Group {
            if let key = subject.key {
                conversation(subject, key: key)
            } else {
                InboxSummaryCard(item: item)
            }
        }
        .task(id: item.detailsKey ?? item.id) { await hub.inboxThreads.loadIfStale(item) }
        .conversationWaitTelemetry(subject, threads: hub.inboxThreads)
        .prefetchesMergeInfo(subject.ref, conversation: hub.inboxThreads.conversation(for: subject))
    }

    @ViewBuilder private func conversation(_ subject: InboxSubject, key: String) -> some View {
        let threads = hub.inboxThreads
        if let conversation = threads.conversation(for: subject) {
            DiffWebView(
                page: window.inboxPage,
                document: DiffDocument(
                    key: key, version: 0, patch: nil, comments: [], threads: DiffThreads(key: key, comments: [], threads: [:], overall: []),
                    viewState: SavedDrafts.load(key), diffless: true),
                header: InboxThreadHeader.make(item, conversation: conversation, key: key),
                timeline: threads.timeline(for: subject), pane: .conversation)
            .findable(window.inboxPage.webView, finder: window.finder)
            .safeAreaInset(edge: .top, spacing: 0) {
                if let model = threads.model(for: subject) { ConversationErrorBanner(model: model) }
            }
        } else if let error = threads.error(for: subject) {
            ContentUnavailableView {
                Label("Couldn't load the \(item.kind.label.lowercased())", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                Button("Try Again") { Task { await threads.load(subject) } }
                Button("Open in Browser") { inbox.openInBrowser(item) }
            }
        } else {
            VStack(spacing: 10) {
                ProgressView()
                Text("Loading \(item.location) from GitHub…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// A thread LGTM can't render: what it is and why it's in the inbox, and the way to its GitHub page.
struct InboxSummaryCard: View {
    @Environment(InboxPoller.self) private var inbox
    let item: InboxItem

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                card.frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
        }
    }

    private var card: some View {
        VStack(spacing: 0) {
            icon
            Text(item.kind.label.uppercased())
                .font(.caption.weight(.semibold))
                .tracking(0.6)
                .foregroundStyle(.secondary)
                .padding(.top, 16)
            Text(item.title)
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .padding(.top, 4)
            Text(item.repo)
                .foregroundStyle(.secondary)
                .padding(.top, 4)
            facts
                .padding(.top, 22)
            actions
                .padding(.top, 22)
            Text("\(AppName.display) doesn't show \(item.kind.pluralLabel) yet.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.top, 12)
        }
        .frame(maxWidth: 460)
        .padding(.horizontal, 32)
        .padding(.vertical, 48)
    }

    private var icon: some View {
        GlyphImage(item.glyph.symbol)
            .font(.system(size: 26, weight: .medium))
            .foregroundStyle(item.glyph.color)
            .frame(width: 60, height: 60)
            .background(item.glyph.color.opacity(0.13), in: .rect(cornerRadius: 16))
    }

    private var facts: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 9) {
            fact("Reason", Text(item.reasonLabel))
            fact("Updated", Text("\(item.updatedAt.formatted(.relative(presentation: .named))), \(item.updatedAt.formatted(date: .abbreviated, time: .shortened))"))
            if let state = item.details?.state { fact("State", Text(state.label)) }
            if let author = item.details?.author { fact("Author", Text(author)) }
            fact("Status", Text(status))
        }
        .font(.callout)
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .frame(minWidth: 300)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
    }

    private func fact(_ title: String, _ value: Text) -> some View {
        GridRow {
            Text(title)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.trailing)
            value
        }
    }

    private var status: String {
        if item.doneOnGitHub { return "Done on GitHub" }
        return item.unread ? "Unread" : "Read"
    }

    private var actions: some View {
        HStack(spacing: 10) {
            Button("Open in Browser", systemImage: "safari") { inbox.openInBrowser(item) }
                .buttonStyle(.borderedProminent)
        }
        .controlSize(.large)
    }
}

/// Native mode's inspector for a PR or issue: state, checks, reviewers, assignees and labels, editable as GitHub allows.
struct InboxInspector: View {
    let item: InboxItem
    let threads: InboxThreadModel

    var body: some View {
        let subject = InboxSubject(item)
        InspectorPane {
            if let model = threads.model(for: subject), let conversation = model.conversation, let ref = subject.ref {
                InspectorSection("Status") { StatusRows(conversation: conversation) }
                if !conversation.isIssue {
                    ChecksSection(conversation: conversation)
                    let editable = conversation.can.update && conversation.state == "OPEN"
                    ReviewersSection(
                        reviewers: threads.reviewers(for: subject), conversation: model,
                        destination: editable ? .pullRequest(ref) : nil, ref: ref)
                }
                AssigneesSection(model: model, repo: ref.repo)
                LabelsSection(model: model, repo: ref.repo)
            } else if let error = threads.error(for: subject) {
                Text(error).font(.callout).foregroundStyle(.secondary).padding(.vertical, 12)
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.vertical, 24)
            }
        }
        .conversationWaitTelemetry(subject, threads: threads)
    }
}

extension View {
    /// Records the wait for an inbox thread's conversation while this view shows it.
    func conversationWaitTelemetry(_ subject: InboxSubject, threads: InboxThreadModel) -> some View {
        let model = threads.model(for: subject)
        return waitTelemetry(
            .conversation, subject: subject.ref?.waitSubject, ready: threads.conversation(for: subject) != nil,
            failed: threads.error(for: subject) != nil, loading: model?.loadingFor, loadedBy: model?.loadedBy)
    }
}
