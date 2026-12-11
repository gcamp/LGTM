import SwiftUI

/// The selected review's files and comments; clicking one scrolls the diff to it.
struct FileInspector: View {
    let model: ReviewModel
    let page: DiffPage

    private enum Item: Hashable {
        case file(Int)
        case comment(String)
    }

    var body: some View {
        let commentCounts = Dictionary(grouping: model.comments, by: \.path).mapValues(\.count)
        List(selection: selection) {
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
                ForEach(model.comments) { comment in
                    CommentRow(comment: comment, isOutdated: model.outdatedCommentIDs.contains(comment.id), page: page)
                        .tag(Item.comment(comment.id))
                }
            }
        }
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

private struct CommentRow: View {
    let comment: ReviewComment
    let isOutdated: Bool
    let page: DiffPage

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(comment.location)
                    .font(.caption.monospaced())
                    .foregroundStyle(isOutdated ? Color.secondary : Color.accentColor)
                    .strikethrough(isOutdated)
                    .lineLimit(1)
                    .truncationMode(.head)
                Spacer(minLength: 4)
                if isOutdated {
                    Button("Delete", systemImage: "trash") { page.call("deleteComment", comment.id) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Not in this diff; delete the comment")
                }
            }
            Text(comment.text)
                .font(.callout)
                .lineLimit(2)
        }
    }
}
