import SwiftUI

/// Keep the original request even if GitHub later hides a resolved thread.
struct FeedbackSnapshot: Codable, Hashable, Sendable {
    struct Item: Codable, Hashable, Sendable {
        var title: String
        var path: String?
        var body: String
        var url: String?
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
                        url: thread.comments.first?.url)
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
    @Environment(\.dismiss) private var dismiss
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
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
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
                        changes(from: comment.sentHead, path: comment.path)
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
                                changes(from: snapshot.head, path: item.path)
                            }
                        }
                    }
                }
            }
            .textSelection(.enabled)
        }
        .padding(20)
        .frame(minWidth: 650, idealWidth: 800, minHeight: 450, idealHeight: 600)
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

    @ViewBuilder private func changes(from head: String?, path: String?) -> some View {
        if let tip = model.diff?.tip, let directory = model.context?.repoPath ?? model.context?.workingDirectory,
           let base = head ?? model.diff?.from {
            VerificationPatch(directory: directory, base: base, tip: tip, path: path, fallback: head == nil)
                .id([directory, base, tip, path])
        } else {
            Text("A local checkout and both commits are needed to compare changes.").foregroundStyle(.secondary)
        }
    }
}

private struct VerificationPatch: View {
    let directory: String
    let base: String
    let tip: String
    let path: String?
    let fallback: Bool
    @State private var expanded = false
    @State private var patch: String?

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            if let patch {
                ScrollView([.horizontal, .vertical]) {
                    Text(patch).font(.system(.callout, design: .monospaced)).fixedSize()
                }.frame(height: 220)
            } else if expanded {
                ProgressView().controlSize(.small).task {
                    do {
                        let output = try await Shell.run(
                            ["git", "--literal-pathspecs", "diff", "--no-color", "--no-ext-diff", "--no-textconv",
                             "--end-of-options", base, tip, "--"] + (path.map { [$0] } ?? []), in: directory)
                        patch = output.isEmpty ? "No changes in this comparison." : output
                    } catch { patch = error.localizedDescription }
                }
            }
        } label: {
            Text("\(fallback ? "Current diff" : "Changes since feedback") · \(path == nil ? "All files" : "This file") · \(base.prefix(8))…\(tip.prefix(8))")
        }
    }
}
