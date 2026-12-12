import SwiftUI

/// The selected review's files and comments, clicking one scrolls the diff to it; then its project's notes.
struct FileInspector: View {
    @Environment(AppStore.self) private var store
    @Environment(ReviewHub.self) private var hub
    let model: ReviewModel
    let page: DiffPage
    @AppStorage("inspectorShowsProjectNotes") private var showsProjectNotes = true

    private enum Item: Hashable {
        case file(Int)
        case comment(String)
    }

    var body: some View {
        let commentCounts = Dictionary(grouping: model.comments, by: \.path).mapValues(\.count)
        List(selection: selection) {
            // A trial has no Conversation view, so its reviewers are picked here.
            if model.context?.trial != nil { ReviewersSection(model: model) }
            Section {
                ForEach(Array(model.files.enumerated()), id: \.offset) { index, file in
                    FileRow(file: file, commentCount: commentCounts[file.path] ?? 0)
                        .tag(Item.file(index))
                }
            } header: {
                HStack {
                    Text("Files  \(model.files.count)")
                    Spacer()
                    Button("Expand All") { page.call("setAllCollapsed", false) }
                    Button("Collapse All") { page.call("setAllCollapsed", true) }
                }
                .buttonStyle(.borderless)
            }
            Section("Comments  \(model.comments.count)") {
                if model.comments.isEmpty {
                    Text("Click a line in the diff to comment; shift-click to extend to a range.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                let threads = model.threads.threads
                ForEach(model.comments) { comment in
                    CommentRow(
                        comment: comment, messages: threads[comment.id] ?? [],
                        isOutdated: model.outdatedCommentIDs.contains(comment.id), model: model, page: page)
                        .tag(Item.comment(comment.id))
                }
            }
            if let project = store.project(for: model.target) {
                Section {
                    if showsProjectNotes { ProjectNotesPreview(project: project) }
                } header: {
                    projectNotesHeader
                }
            }
        }
    }

    private var projectNotesHeader: some View {
        HStack {
            Button {
                showsProjectNotes.toggle()
            } label: {
                Label("Project notes", systemImage: showsProjectNotes ? "chevron.down" : "chevron.right")
            }
            .help(showsProjectNotes ? "Hide the project's notes" : "Show the project's notes")
            Spacer()
            Button("Open Project") { hub.showProject(of: model.target) }
                .help("Show the project page (⇧⌘N)")
        }
        .buttonStyle(.borderless)
    }

    /// Follows the file scrolled into view; picking a row scrolls the diff instead of just highlighting it.
    private var selection: Binding<Item?> {
        Binding(get: { model.currentFileIndex.map(Item.file) }, set: { item in
            switch item {
            case .file(let index): page.call("jumpToFile", index)
            case .comment(let id): page.call("jumpToComment", id)
            case nil: break
            }
        })
    }
}

/// The project's NOTES.md, re-read whenever anything under ~/.lgtm/projects changes.
struct ProjectNotesPreview: View {
    @Environment(ProjectStore.self) private var projects
    let project: Project
    @State private var notes = ""

    var body: some View {
        Group {
            if ProjectStore.hasNotes(notes, name: project.name) {
                MarkdownView(markdown: notes)
                    .font(.callout)
            } else {
                Text("No notes yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: project.id) { notes = ProjectStore.notes(project.id) }
        .onChange(of: projects.notesRevision) { notes = ProjectStore.notes(project.id) }
    }
}

private struct FileRow: View {
    let file: DiffFile
    let commentCount: Int

    var body: some View {
        let slash = file.path.lastIndex(of: "/")
        let name = slash.map { String(file.path[file.path.index(after: $0)...]) } ?? file.path
        let directory = slash.map { String(file.path[...$0]) } ?? ""
        HStack(spacing: 6) {
            Text(file.status)
                .font(.caption.monospaced().weight(.semibold))
                .foregroundStyle(statusColor)
                .frame(width: 12)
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
            Text("+\(file.adds)").foregroundStyle(.green)
            Text("−\(file.dels)").foregroundStyle(.red)
        }
        .font(.caption.monospacedDigit())
        .help(file.oldPath.map { $0 == file.path ? file.path : "\($0) → \(file.path)" } ?? file.path)
    }

    private var statusColor: Color {
        switch file.status {
        case "A": .green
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
                    Label("\(claudeReplies)", systemImage: "text.bubble.fill").foregroundStyle(.green)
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
                    .foregroundStyle(message.author == "claude" ? Color.green : Color.secondary)
                Text(Self.markdown(message.body)).font(.caption)
            }
        }
    }

    private static func markdown(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}
