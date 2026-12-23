import SwiftUI

/// The inspector's Reviewers section: who is asked and where they stand, with add, remove and re-request.
struct ReviewersSection: View {
    let reviewers: ReviewersModel
    let conversation: ConversationModel
    /// Where picks go; nil when the viewer can't change reviewers, which leaves the list read-only.
    let destination: ReviewerDestination?
    let ref: PullRequestRef?
    var context: ReviewContext?
    var files: [DiffFile] = []
    @State private var showsPicker = DebugUI.showsReviewerPicker
    @State private var removing: ReviewerEntry?

    init(
        reviewers: ReviewersModel, conversation: ConversationModel, destination: ReviewerDestination?, ref: PullRequestRef?,
        context: ReviewContext? = nil, files: [DiffFile] = []
    ) {
        self.reviewers = reviewers
        self.conversation = conversation
        self.destination = destination
        self.ref = ref
        self.context = context
        self.files = files
    }

    /// A review's: a trial or draft holds picks until it is published.
    init(model: ReviewModel) {
        let destination = model.context.flatMap { ReviewerDestination.resolve($0, isDraft: model.conversation.conversation?.isDraft) }
        let editable = model.conversation.conversation.map(\.can.update) ?? true
        self.init(
            reviewers: model.reviewers, conversation: model.conversation, destination: editable ? destination : nil,
            ref: model.pullRequestRef, context: model.context, files: model.files)
    }

    var body: some View {
        let github = conversation.conversation
        let entries = reviewers.entries(conversation: github, destination: destination)
        let canAdd = destination != nil && (github.map { $0.state == "OPEN" && $0.can.requestReviewers } ?? true)
        InspectorSection("Reviewers", headerAction: canAdd ? { showsPicker.toggle() } : nil) {
            // Inline under the header, so it opens by the pointer and never covers the reviewers just picked.
            if canAdd, showsPicker, let destination {
                AddReviewerPicker(reviewers: reviewers, excluded: reviewers.excluded(entries, conversation: github)) {
                    candidate in
                    Task { await reviewers.add(candidate, to: destination, conversation: conversation) }
                } close: {
                    showsPicker = false
                }
                .task { await reviewers.loadSuggestions(ref: ref, files: files) }
            }
            if entries.isEmpty {
                InspectorPlaceholder("No reviewers")
            }
            ForEach(entries) { entry in
                if destination == nil {
                    ReviewerRow(entry: entry)
                } else {
                    ReviewerRow(entry: entry) {
                        if entry.status == .held {
                            remove(entry, destination: destination)
                        } else {
                            removing = entry
                        }
                    } rerequest: {
                        guard let ref else { return }
                        Task { await reviewers.rerequest(entry.actor.login, on: ref, conversation: conversation) }
                    }
                }
            }
            if canAdd, let destination, destination.holdsReviewers, entries.contains(where: { $0.status == .held }) {
                Text("Will be requested when published. GitHub doesn't notify reviewers of a draft.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let error = reviewers.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        } accessory: {
            if canAdd {
                InspectorPickerButton(title: "Add Reviewer", systemImage: "plus", isOpen: $showsPicker)
            }
        }
        // Initial too: the request can come before this section shows, as when the button switches to Conversation.
        .onChange(of: reviewers.pickerRequested, initial: true) { _, requested in
            guard requested else { return }
            reviewers.pickerRequested = false
            if canAdd { showsPicker = true }
        }
        // Keyed on the whole context: a PR's trial is always nil, and its context can arrive after this section shows.
        .task(id: context) {
            if let context { reviewers.prepare(context) }
        }
        .confirmationDialog(
            "Remove the review request for \(removing?.actor.login ?? "")?", isPresented: removingBinding, presenting: removing
        ) { entry in
            Button("Remove Request", role: .destructive) { remove(entry, destination: destination) }
        } message: { _ in
            Text("They are no longer asked to review this pull request on GitHub.")
        }
    }

    private func remove(_ entry: ReviewerEntry, destination: ReviewerDestination?) {
        guard let destination else { return }
        Task { await reviewers.remove(entry.actor.login, from: destination, ref: ref, conversation: conversation) }
    }

    private var removingBinding: Binding<Bool> {
        Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })
    }
}

/// A reviewer and their status; without `remove` and `rerequest` it only shows them, as in the inbox.
struct ReviewerRow: View {
    let entry: ReviewerEntry
    var remove: (() -> Void)?
    var rerequest: (() -> Void)?

    @State private var isHovered = false

    var body: some View {
        let style = ReviewerStatusStyle(entry.status)
        HStack(spacing: InspectorMetrics.spacing) {
            ReviewerAvatar(url: entry.actor.avatarURL, isTeam: entry.isTeam, size: InspectorMetrics.icon)
            Text(entry.actor.login).lineLimit(1).truncationMode(.middle)
            if entry.actor.isBot {
                Text("bot")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                    .overlay(Capsule().strokeBorder(.quaternary))
            }
            Spacer(minLength: 4)
            if entry.isPending {
                ProgressView().controlSize(.mini)
            } else if (isHovered || DebugUI.forcesHover) && hasControl {
                control
            } else {
                Image(systemName: style.symbol)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(style.color)
                    .frame(width: 18)
                    .help(style.title)
                    .accessibilityLabel(style.title)
            }
        }
        .frame(minHeight: 20)
        .contentShape(.rect)
        .onHover { isHovered = $0 }
        .contextMenu {
            if let rerequest, entry.canRerequest { Button("Re-request Review", action: rerequest) }
            if let remove, entry.canRemove { Button(entry.status == .held ? "Don't Request" : "Remove Request", action: remove) }
        }
    }
}

extension ReviewerRow {
    /// On hover the status gives way to the one change the row allows: remove a request, or re-request a review.
    private var hasControl: Bool {
        (remove != nil && entry.canRemove) || (rerequest != nil && entry.canRerequest)
    }

    @ViewBuilder private var control: some View {
        if let remove, entry.canRemove {
            Button("Remove", systemImage: "xmark", action: remove)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .help(entry.status == .held ? "Don't request \(entry.actor.login)" : "Remove the review request")
        } else if let rerequest, entry.canRerequest {
            Button("Re-request Review", systemImage: "arrow.clockwise", action: rerequest)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .frame(width: 18)
                .help("Re-request review from \(entry.actor.login)")
        }
    }
}

/// A reviewer's status as the inspector shows it.
private struct ReviewerStatusStyle {
    let title: String
    let symbol: String
    let color: Color

    init(_ status: ReviewerEntry.Status) {
        switch status {
        case .requested: (title, symbol, color) = ("Requested", "clock", .orange)
        case .held: (title, symbol, color) = ("On publish", "paperplane", .secondary)
        case .reviewed("APPROVED"): (title, symbol, color) = ("Approved", "checkmark", .statusGreen)
        case .reviewed("APPROVAL_RECOMMENDED"): (title, symbol, color) = ("Recommended approval", "checkmark", .secondary)
        case .reviewed("CHANGES_REQUESTED"): (title, symbol, color) = ("Changes requested", "exclamationmark.bubble", .red)
        case .reviewed("DISMISSED"): (title, symbol, color) = ("Dismissed", "minus.circle", .secondary)
        case .reviewed: (title, symbol, color) = ("Commented", "text.bubble", .secondary)
        }
    }
}

struct ReviewerAvatar: View {
    let url: String?
    let isTeam: Bool
    let size: CGFloat

    var body: some View {
        AsyncImage(url: url.flatMap(URL.init(string:))) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else {
                Image(systemName: isTeam ? "person.2.fill" : "person.fill")
                    .font(.system(size: size * 0.5))
                    .foregroundStyle(.secondary)
                    .frame(width: size, height: size)
                    .background(.quaternary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

/// Search field over Claude's and GitHub's suggestions, then the repo's people and teams; Return adds the highlighted one.
struct AddReviewerPicker: View {
    let reviewers: ReviewersModel
    let excluded: Set<String>
    let onAdd: (ReviewerCandidate) -> Void
    let close: () -> Void
    @State private var query = DebugUI.reviewerQuery
    @State private var found: [ReviewerCandidate] = []
    @State private var isSearching = false
    @State private var highlighted = 0
    @FocusState private var searchFocused: Bool

    private static let searchDelay = Duration.milliseconds(250)

    var body: some View {
        let rows = candidates
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search people and teams", text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onSubmit { add(rows) }
                    .onKeyPress(.downArrow) { move(1, in: rows) }
                    .onKeyPress(.upArrow) { move(-1, in: rows) }
                    .onKeyPress(.escape) {
                        close()
                        return .handled
                    }
                if isSearching || reviewers.isLoadingSuggestions { ProgressView().controlSize(.small) }
            }
            .padding(10)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, candidate in
                            if index == 0 || (candidate.source == .search) != (rows[index - 1].source == .search) {
                                groupHeader(candidate.source == .search ? "People and teams" : "Suggested")
                            }
                            CandidateRow(candidate: candidate, isHighlighted: index == highlighted)
                                .id(candidate.id)
                                .onTapGesture { onAdd(candidate) }
                                .onHover { if $0 { highlighted = index } }
                        }
                        if rows.isEmpty { emptyState }
                    }
                    .padding(.vertical, 4)
                }
                .frame(maxHeight: 260)
                .fixedSize(horizontal: false, vertical: true)
                .onChange(of: highlighted) { _, index in
                    if rows.indices.contains(index) { proxy.scrollTo(rows[index].id) }
                }
            }
        }
        .inspectorPicker()
        .task { searchFocused = true }
        .onChange(of: query) { highlighted = 0 }
        .task(id: query) { await search(query) }
    }

    private var candidates: [ReviewerCandidate] {
        let hits = query.trimmingCharacters(in: .whitespaces).isEmpty ? [] : found
        return ReviewerSuggestions.merge(
            [reviewers.claude, reviewers.github, reviewers.maintainers, hits], excluding: excluded, query: query)
    }

    @ViewBuilder private var emptyState: some View {
        let text = if reviewers.isLoadingSuggestions || isSearching {
            "Looking for reviewers…"
        } else if query.isEmpty {
            "No suggestions. Type a name to search."
        } else {
            "No one matches “\(query)”."
        }
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(12)
    }

    private func groupHeader(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 2)
    }

    private func search(_ text: String) async {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, let repo = reviewers.repo else {
            found = []
            return
        }
        do {
            try await Task.sleep(for: Self.searchDelay)
        } catch {
            return
        }
        isSearching = true
        defer { isSearching = false }
        let results = await ReviewerDirectory.shared.search(repo: repo, query: text)
        if !Task.isCancelled { found = results }
    }

    private func move(_ delta: Int, in rows: [ReviewerCandidate]) -> KeyPress.Result {
        guard !rows.isEmpty else { return .ignored }
        highlighted = min(max(highlighted + delta, 0), rows.count - 1)
        return .handled
    }

    private func add(_ rows: [ReviewerCandidate]) {
        guard rows.indices.contains(highlighted) else { return }
        onAdd(rows[highlighted])
        query = ""
    }
}

private struct CandidateRow: View {
    let candidate: ReviewerCandidate
    let isHighlighted: Bool

    var body: some View {
        HStack(spacing: 8) {
            ReviewerAvatar(url: candidate.avatarURL, isTeam: candidate.isTeam, size: 26)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(candidate.login).fontWeight(.medium).lineLimit(1)
                    if let name = candidate.name, name != candidate.login {
                        Text(name).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                if let reason = candidate.reason {
                    Label {
                        Text(reason).lineLimit(2)
                    } icon: {
                        Image(systemName: sourceSymbol).foregroundStyle(sourceColor)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isHighlighted ? Color.accentColor.opacity(0.18) : .clear, in: .rect(cornerRadius: 6))
        .padding(.horizontal, 4)
        .contentShape(.rect)
    }

    private var sourceSymbol: String {
        switch candidate.source {
        case .claude: "sparkles"
        case .github: "arrow.triangle.pull"
        case .maintainer: "clock.arrow.circlepath"
        case .search: "person"
        }
    }

    private var sourceColor: Color {
        switch candidate.source {
        case .claude: .orange
        case .github: .purple
        case .maintainer, .search: .secondary
        }
    }
}
