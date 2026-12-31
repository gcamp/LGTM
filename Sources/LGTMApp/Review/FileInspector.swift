import SwiftUI

/// The selected review's files and comments, clicking one scrolls the diff to it; then its project's notes.
struct FileInspector: View {
    @Environment(AppStore.self) private var store
    let model: ReviewModel
    let page: DiffPage

    var body: some View {
        let commentCounts = Dictionary(grouping: model.comments, by: \.path).mapValues(\.count)
        InspectorPane {
            // A trial has no Conversation view, so its reviewers are picked here.
            if model.context?.trial != nil { ReviewersSection(model: model) }
            InspectorSection("Files", count: model.files.count) {
                VStack(spacing: 1) {
                    ForEach(Array(model.files.enumerated()), id: \.offset) { index, file in
                        InspectorClickableRow(isSelected: model.currentFileIndex == index) {
                            page.call("jumpToFile", index)
                        } content: {
                            FileRow(file: file, commentCount: commentCounts[file.path] ?? 0)
                        }
                    }
                }
            } accessory: {
                HStack(spacing: 2) {
                    InspectorHeaderButton(title: "Expand All Files", systemImage: "rectangle.expand.vertical") {
                        page.call("setAllCollapsed", false)
                    }
                    InspectorHeaderButton(title: "Collapse All Files", systemImage: "rectangle.compress.vertical") {
                        page.call("setAllCollapsed", true)
                    }
                }
            }
            InspectorSection("Comments", count: model.comments.count) {
                if model.comments.isEmpty {
                    Text("Click a line in the diff to comment; shift-click to extend to a range.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                let threads = model.threads.threads
                VStack(spacing: 1) {
                    ForEach(model.comments) { comment in
                        InspectorClickableRow(isSelected: false) {
                            page.call("jumpToComment", comment.id)
                        } content: {
                            CommentRow(
                                comment: comment, messages: threads[comment.id] ?? [],
                                isOutdated: model.outdatedCommentIDs.contains(comment.id), model: model, page: page)
                        }
                    }
                }
            }
            if let project = store.project(for: model.target) {
                ProjectNotesSection(project: project, target: model.target)
            }
        }
    }
}

/// An inspector section with the review's project notes, folded or not across reviews.
struct ProjectNotesSection: View {
    @Environment(ReviewHub.self) private var hub
    @AppStorage("inspectorShowsProjectNotes") private var showsProjectNotes = true
    let project: Project
    let target: ReviewTarget

    var body: some View {
        InspectorSection("Project Notes") {
            if showsProjectNotes { ProjectNotesPreview(project: project) }
        } accessory: {
            HStack(spacing: 2) {
                InspectorHeaderButton(title: "Open Project (⇧⌘N)", systemImage: "arrow.up.forward.square") {
                    hub.navigation.showProject(of: target)
                }
                InspectorHeaderButton(
                    title: showsProjectNotes ? "Hide the Project's Notes" : "Show the Project's Notes",
                    systemImage: showsProjectNotes ? "chevron.up" : "chevron.down"
                ) {
                    withAnimation(.snappy(duration: 0.2)) { showsProjectNotes.toggle() }
                }
            }
        }
    }
}

/// The project's NOTES.md, re-read whenever anything under the Projects folder changes.
struct ProjectNotesPreview: View {
    @Environment(ProjectStore.self) private var projects
    let project: Project

    var body: some View {
        let notes = projects.cachedNotes(project.id)
        Group {
            if ProjectStore.hasNotes(notes, name: project.name) {
                MarkdownView(markdown: notes, id: project.id, style: .compact)
            } else {
                Text("No notes yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct FileRow: View {
    let file: DiffFile
    let commentCount: Int

    var body: some View {
        let slash = file.path.lastIndex(of: "/")
        let name = slash.map { String(file.path[file.path.index(after: $0)...]) } ?? file.path
        let directory = slash.map { String(file.path[...$0]) } ?? ""
        HStack(spacing: InspectorMetrics.spacing) {
            Text(file.status)
                .font(.caption.monospaced().weight(.semibold))
                .foregroundStyle(statusColor)
                .frame(width: InspectorMetrics.icon)
            VStack(alignment: .leading, spacing: 0) {
                Text(name).lineLimit(1).truncationMode(.middle)
                if !directory.isEmpty {
                    Text(directory)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
            Spacer(minLength: 4)
            if commentCount > 0 {
                Label("\(commentCount)", systemImage: "text.bubble")
                    .foregroundStyle(.orange)
                    .help(commentCount == 1 ? "1 comment" : "\(commentCount) comments")
            }
            Text("+\(file.adds)").foregroundStyle(.statusGreen)
            Text("−\(file.dels)").foregroundStyle(.red)
        }
        .font(.caption.monospacedDigit())
        .help(file.oldPath.map { $0 == file.path ? file.path : "\($0) → \(file.path)" } ?? file.path)
    }

    private var statusColor: Color {
        switch file.status {
        case "A": .statusGreen
        case "D": .red
        case "R": .purple
        default: .blue
        }
    }
}

/// A comment and, once sent, its thread; an outdated one keeps its quoted lines and replies here since the diff can't show it.
private struct CommentRow: View {
    let comment: ReviewComment
    let messages: [DiffThreads.Message]
    let isOutdated: Bool
    let model: ReviewModel
    let page: DiffPage

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                if let shortId = comment.shortId {
                    Text(shortId).font(.caption.monospaced().weight(.semibold)).foregroundStyle(.secondary)
                }
                Text(comment.location)
                    .font(.caption.monospaced())
                    .foregroundStyle(isOutdated || comment.isResolved ? Color.secondary : Color.accentColor)
                    .lineLimit(1)
                    .truncationMode(.head)
                Spacer(minLength: 4)
                actions
            }
            HStack(spacing: 6) {
                status
                let claudeReplies = messages.filter { $0.author == "claude" }.count
                if claudeReplies > 0 {
                    Label("\(claudeReplies)", systemImage: "text.bubble.fill").foregroundStyle(.statusGreen)
                        .help(claudeReplies == 1 ? "1 reply from Claude" : "\(claudeReplies) replies from Claude")
                }
            }
            .font(.caption2)
            Text(comment.text)
                .font(.callout)
                .lineLimit(isOutdated ? nil : 2)
            if isOutdated { outdatedDetail }
        }
        .opacity(comment.isResolved ? 0.6 : 1)
    }

    @ViewBuilder private var status: some View {
        if isOutdated {
            Text("Outdated").foregroundStyle(.orange)
        }
        if !comment.isSent {
            Text("Pending").foregroundStyle(.orange)
        } else if comment.isResolved {
            Text("Resolved").foregroundStyle(.secondary)
        } else if messages.contains(where: \.pending) {
            Text("Reply queued").foregroundStyle(.orange)
        }
    }

    @ViewBuilder private var actions: some View {
        if comment.isSent {
            Button(comment.isResolved ? "Unresolve" : "Resolve", systemImage: comment.isResolved ? "arrow.uturn.backward" : "checkmark") {
                model.setResolved(comment.id, !comment.isResolved)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help(comment.isResolved ? "Reopen this thread" : "Mark this thread resolved")
        }
        if isOutdated {
            Button("Delete", systemImage: "trash") { page.call("deleteComment", comment.id) }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Not in this diff; delete the comment and its thread")
        }
    }

    /// The lines the comment was made on, then the conversation, since the diff no longer has them.
    @ViewBuilder private var outdatedDetail: some View {
        if !comment.lines.isEmpty {
            Text(comment.lines.prefix(8).joined(separator: "\n"))
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(8)
                .padding(4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 4))
        }
        ForEach(messages, id: \.id) { message in
            VStack(alignment: .leading, spacing: 1) {
                Text(message.author == "claude" ? "Claude" : (message.pending ? "You (queued)" : "You"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(message.author == "claude" ? Color.statusGreen : Color.secondary)
                Text(AttributedString(inlineMarkdown: message.body)).font(.caption)
            }
        }
    }
}
