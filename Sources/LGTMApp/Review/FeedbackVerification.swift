import SwiftUI

/// Keep the original request even if GitHub later hides a resolved thread.
struct FeedbackSnapshot: Codable, Hashable, Sendable {
    struct Item: Codable, Hashable, Sendable {
        var title: String
        var path: String?
        var body: String
        var url: String?
        var line: Int?
    }

    var head: String?
    var items: [Item]
    var verified: Set<Int> = []

    init(_ feedback: ReviewFeedback, head: String?) {
        self.head = head
        items = feedback.threads.map { thread in
            let location = thread.path + (thread.line.map { ":\($0)" } ?? "")
            return Item(title: location + (thread.isOutdated ? " (outdated)" : ""), path: thread.path,
                        body: thread.comments.map { "@\($0.author)  \($0.body)" }.joined(separator: "\n\n"),
                        url: thread.comments.first?.url, line: thread.isOutdated ? nil : thread.line)
        }
        for review in feedback.reviews {
            items.append(Item(title: "Review by @\(review.comment.author)", body: review.comment.body, url: review.comment.url))
        }
        for comment in feedback.comments {
            items.append(Item(title: "Comment by @\(comment.author)", body: comment.body, url: comment.url))
        }
    }

    mutating func toggle(_ index: Int) {
        guard items.indices.contains(index) else { return }
        if !verified.insert(index).inserted { verified.remove(index) }
    }
}

struct FeedbackVerification: View {
    @Environment(QuickActionRunner.self) private var runner
    let model: ReviewModel

    private var run: QuickActionRun? {
        runner.runs.last { $0.target == model.target && $0.verification != nil }
    }

    var body: some View {
        let comments = model.comments.filter(\.isSent)
        let messages = model.threads.threads
        let snapshot = run?.verification
        let count = comments.count + (snapshot?.items.count ?? 0)
        let done = comments.filter(\.isResolved).count + (snapshot?.verified.count ?? 0)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Verify Feedback").font(.title2.bold())
                Spacer()
                Text("\(done) of \(count) verified").foregroundStyle(.secondary)
            }
            ProgressView(value: Double(done), total: Double(max(count, 1)))
            List {
                ForEach(comments) { comment in
                    entry(comment.location, verified: comment.isResolved, toggle: {
                        model.setResolved(comment.id, !comment.isResolved)
                    }) {
                        Text(comment.text)
                        Text(comment.lines.joined(separator: "\n")).font(.system(.caption, design: .monospaced))
                        ForEach(messages[comment.id] ?? [], id: \.id) { message in
                            Text(message.author == "you" ? "You" : "Agent").font(.headline)
                            Text(message.body)
                        }
                        if messages[comment.id]?.last?.author != "claude" {
                            Text("Awaiting reply").foregroundStyle(.secondary)
                        }
                        changes(from: comment.sentHead, path: comment.path, start: comment.newStart, end: comment.newEnd)
                    }
                }
                if let run, let snapshot {
                    Section("Address review comments · \(run.startedAt.formatted()) · Verified locally only") {
                        ForEach(snapshot.items.indices, id: \.self) { i in
                            let item = snapshot.items[i]
                            entry(item.title, verified: snapshot.verified.contains(i), toggle: {
                                runner.toggleVerification(job: run.jobId, index: i)
                            }) {
                                Text(item.body)
                                ForEach(replies(to: item, since: run.startedAt), id: \.id) { reply in
                                    Text("@\(reply.author.login)  \(reply.body)")
                                }
                                if let raw = item.url, let url = URL(string: raw), url.scheme == "https" {
                                    Link("Open discussion on GitHub", destination: url)
                                }
                                changes(from: snapshot.head, path: item.path, start: item.line)
                            }
                        }
                    }
                }
            }
            .textSelection(.enabled)
        }
        .foregroundStyle(.primary)
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
        .task { await model.loadOrRefresh() }
    }

    private func replies(to item: FeedbackSnapshot.Item, since start: Date) -> [ConversationComment] {
        guard item.path != nil, let url = item.url, let conversation = model.conversation.conversation else { return [] }
        let threads = conversation.items.flatMap(\.threads)
        return threads.filter { ($0.replyTo ?? $0.comments.first)?.url == url }
            .flatMap(\.comments).filter { $0.at > start && $0.url != url }.sorted { $0.at < $1.at }
    }

    private func entry(_ title: String, verified: Bool, toggle: @escaping () -> Void,
                       @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: verified ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(verified ? Color.green : Color.secondary)
                Text(title).font(.headline)
                Spacer()
                Button(verified ? "Reopen" : "Verify", action: toggle).buttonStyle(.bordered)
            }
            content()
        }.padding(.vertical, 8)
    }

    @ViewBuilder private func changes(from head: String?, path: String?, start: Int?, end: Int? = nil) -> some View {
        if let tip = model.diff?.tip, let directory = model.context?.repoPath ?? model.context?.workingDirectory,
           let base = head ?? model.diff?.from {
            VerificationPatch(directory: directory, base: base, tip: tip, path: path, fallback: head == nil,
                              lines: start.map { $0...max($0, end ?? $0) })
                .id([directory, base, tip, path])
        } else {
            Text("A local checkout and both commits are needed to compare changes.").foregroundStyle(.secondary)
        }
    }
}

/// With zero context each hunk is a single edit. The old side is the revision the reviewer saw.
struct FeedbackDiff {
    let rows: [String]
    let summary: String
    let filtered: Bool

    init(_ patch: String, lines: ClosedRange<Int>?) {
        let all = patch.split(separator: "\n").map(String.init)
        guard let lines, !all.isEmpty else {
            rows = all
            summary = all.isEmpty ? "No changes" : "Changes"
            filtered = false
            return
        }

        var direct: [String] = []
        var adjacent: [String] = []
        var destination: Bool?
        var foundHunk = false
        for row in all {
            if let match = row.firstMatch(of: /^@@ -(\d+)(?:,(\d+))? \+\d+(?:,\d+)? @@/),
               let first = Int(match.1) {
                foundHunk = true
                destination = nil
                let count = match.2.flatMap { Int($0) } ?? 1
                if count == 0 {
                    // A pure insertion is anchored after the preceding old line.
                    if (lines.lowerBound - 1...lines.upperBound).contains(first) { destination = false }
                } else if lines.overlaps(first...(first + count - 1)) {
                    destination = true
                }
            }
            if let destination {
                if destination { direct.append(row) } else { adjacent.append(row) }
            }
        }
        filtered = foundHunk
        if !foundHunk {
            rows = all
            summary = "File changes"
        } else if !direct.isEmpty {
            rows = direct
            summary = "Changed at your comment"
        } else if !adjacent.isEmpty {
            rows = adjacent
            summary = "Added beside your comment"
        } else {
            rows = []
            summary = "Commented lines unchanged · Other edits in this file"
        }
    }
}

private struct VerificationPatch: View {
    let directory: String
    let base: String
    let tip: String
    let path: String?
    let fallback: Bool
    let lines: ClosedRange<Int>?
    @State private var showAll = false
    @State private var patch: String?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let failure {
                Text("Couldn’t load changes. \(failure)").foregroundStyle(.orange)
            } else if let patch {
                let diff = FeedbackDiff(patch, lines: fallback ? nil : lines)
                HStack {
                    Text(fallback ? "Current diff" : diff.summary).font(.headline)
                    Spacer()
                    Text("\(base.prefix(8))…\(tip.prefix(8))").monospaced().foregroundStyle(.secondary)
                }
                if patch.isEmpty {
                    Text(path == nil ? "No commits changed the code." : "No changes to this file.")
                } else {
                    let rows = showAll ? patch.split(separator: "\n").map(String.init) : Array(diff.rows.prefix(40))
                    if !rows.isEmpty {
                        ScrollView(.horizontal) {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(rows.indices, id: \.self) { i in
                                    let row = rows[i]
                                    let tint: Color = row.hasPrefix("+") ? .green : row.hasPrefix("-") ? .red : .secondary
                                    Text(verbatim: row)
                                        .font(.system(.callout, design: .monospaced))
                                        .fixedSize()
                                        .padding(.horizontal, 8).padding(.vertical, 3)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(tint.opacity(0.16))
                                }
                            }
                            .frame(minWidth: 550, alignment: .leading)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    if diff.filtered || diff.rows.count > 40 {
                        Button(showAll ? "Show less" : "Show full diff") { showAll.toggle() }
                            .buttonStyle(.link)
                    }
                }
            } else {
                ProgressView("Loading changes…").controlSize(.small)
            }
        }
        .task {
            do {
                patch = try await Shell.run(
                    ["git", "--literal-pathspecs", "diff", "--no-color", "--no-ext-diff", "--no-textconv",
                     lines == nil || fallback ? "-U3" : "-U0", "--inter-hunk-context=0",
                     "--end-of-options", base, tip, "--"] + (path.map { [$0] } ?? []), in: directory)
            } catch { failure = error.localizedDescription }
        }
    }
}
