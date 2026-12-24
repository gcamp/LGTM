import Foundation

/// Turns a review into the single message Claude receives.
enum ReviewFormatter {
    /// The local-pr skill triggers on messages that start with this.
    static let prefix = "Review from LGTM"

    /// A full review: the overall note, new comments and queued follow-ups on earlier ones.
    static func message(
        for context: ReviewContext, overall: String, comments: [ReviewComment], followUps: [FollowUp],
        threads: [ReviewComment], access: ClaudeAccess = .edit
    ) -> String {
        // Live delivery arrives as a message from another session, so say whose review this is.
        let ask = access == .edit ? "Please address it." : "Please answer it; don't change any code."
        var sections: [String] = [
            "\(prefix) of `\(context.branch)` — \(context.title) (\(openLink(for: context)))\n"
                + "This is \(reviewer)'s own review, sent from their LGTM review app. \(ask)",
        ]
        if let note = projectNote(for: context) { sections.append(note) }
        let overallText = overall.trimmingCharacters(in: .whitespacesAndNewlines)
        if !overallText.isEmpty { sections.append(overallText) }
        sections += followUps.filter { $0.commentId == nil }.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
        for comment in comments {
            sections.append(format(comment))
        }
        for (commentId, texts) in grouped(followUps) {
            let thread = threads.first { $0.shortId == commentId }
            sections.append(formatFollowUp(on: commentId, thread: thread, texts: texts))
        }
        sections.append(access == .edit ? instructions(for: context) : readOnlyInstructions)
        sections.append(replyInstructions(for: context, ids: comments.compactMap(\.shortId) + grouped(followUps).map(\.0)))
        return sections.joined(separator: "\n\n")
    }

    /// Only the queued replies on one thread, sent on their own.
    static func followUp(
        for context: ReviewContext, thread: ReviewComment, followUps: [FollowUp], access: ClaudeAccess = .edit
    ) -> String {
        let commentId = thread.shortId ?? "?"
        var sections = ["\(prefix) — follow-up on [\(commentId)] (`\(thread.location)`) of `\(context.branch)` (\(openLink(for: context))):"]
        sections.append(quote(thread.text))
        sections.append(followUps.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: "\n\n"))
        sections.append(access == .edit
            ? "If it asks for a change, make it with new commits on `\(context.branch)` (never amend, rebase or force-push)."
            : readOnlyInstructions)
        sections.append(replyInstructions(for: context, ids: [commentId]))
        return sections.joined(separator: "\n\n")
    }

    /// Replies in the review's main conversation, on no comment, sent on their own.
    static func overallReply(for context: ReviewContext, followUps: [FollowUp], access: ClaudeAccess = .edit) -> String {
        var sections = ["\(prefix) — reply in the conversation on `\(context.branch)` (\(openLink(for: context))):"]
        sections.append(followUps.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: "\n\n"))
        sections.append(access == .edit
            ? "If it asks for a change, make it with new commits on `\(context.branch)` (never amend, rebase or force-push)."
            : readOnlyInstructions)
        sections.append("Then answer as the local-pr skill shows: "
            + "`lgtm reply \(context.target.storageKey) --overall --body-file - [--commit <sha>…]`.")
        return sections.joined(separator: "\n\n")
    }

    /// Appended when LGTM has to start a new session, which knows nothing about the branch.
    /// `localBranch` is the branch checked out where the session starts: LGTM's own `lgtm/` branch when the PR's branch
    /// is checked out elsewhere.
    static func newSessionNote(for context: ReviewContext, localBranch: String) -> String {
        let origin = context.pullRequest.map { "PR #\($0.number) in \($0.repo)" }
            ?? "local trial `\(context.trial?.id ?? "?")` registered in LGTM"
        var note = "LGTM started this session because no Claude session was running for this branch. "
            + "The work is on `\(context.branch)` (\(origin)), against `\(context.baseRef)`; read its commits for "
            + "context, and follow the local-pr skill."
        if let pr = context.pullRequest, localBranch != context.branch {
            note += " This worktree is on `\(localBranch)`, LGTM's own branch tracking `origin/\(pr.headRefName)`: "
                + "push with `git push origin HEAD:\(pr.headRefName)`, never a plain `git push`."
        }
        return note
    }

    /// Points the session at the project's shared notes, which it reads first and updates before finishing.
    static func projectNote(for context: ReviewContext) -> String? {
        guard let projectId = context.projectId else { return nil }
        let name = context.projectName.map { "“\($0)” " } ?? ""
        return "This branch is part of the LGTM project \(name)(`\(projectId)`). Read its notes at "
            + "`\(LGTMPaths.projectNotes(projectId).path)` first, and update them before you finish as the local-pr skill describes."
    }

    /// Lets the user click from the agent app back to the review.
    private static func openLink(for context: ReviewContext) -> String {
        "[open in LGTM](\(context.target.link.sharedURL().absoluteString))"
    }

    private static var reviewer: String {
        let name = NSFullUserName()
        return name.isEmpty ? "the user" : name
    }

    private static func format(_ comment: ReviewComment) -> String {
        var parts = ["\(comment.label) \(comment.location)"]
        if !comment.lines.isEmpty {
            let longestTicks = comment.lines.map(backtickRun).max() ?? 0
            let fence = String(repeating: "`", count: max(3, longestTicks + 1))
            parts.append("\(fence)diff\n\(comment.lines.joined(separator: "\n"))\n\(fence)")
        }
        parts.append(comment.text.trimmingCharacters(in: .whitespacesAndNewlines))
        return parts.joined(separator: "\n")
    }

    private static func formatFollowUp(on commentId: String, thread: ReviewComment?, texts: [String]) -> String {
        let location = thread.map { " (`\($0.location)`)" } ?? ""
        var parts = ["Follow-up on [\(commentId)]\(location):"]
        if let thread { parts.append(quote(thread.text)) }
        parts.append(texts.joined(separator: "\n\n"))
        return parts.joined(separator: "\n")
    }

    /// Follow-ups per thread, in the order the threads were first replied to.
    private static func grouped(_ followUps: [FollowUp]) -> [(String, [String])] {
        var order: [String] = []
        var texts: [String: [String]] = [:]
        for followUp in followUps {
            guard let commentId = followUp.commentId else { continue }
            if texts[commentId] == nil { order.append(commentId) }
            texts[commentId, default: []].append(followUp.text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return order.map { ($0, texts[$0] ?? []) }
    }

    private static func quote(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n", omittingEmptySubsequences: false)
            .map { "> \($0)" }.joined(separator: "\n")
    }

    private static func instructions(for context: ReviewContext) -> String {
        if let pullRequest = context.pullRequest {
            return "Address each comment with new commits on `\(context.branch)` and push them with a plain `git push` "
                + "(never amend, rebase or force-push). If the change warrants it, update the title/body of "
                + "PR #\(pullRequest.number) with `gh pr edit`."
        }
        var text = "Address each comment with new commits on `\(context.branch)` (never amend, rebase or force-push; don't push)."
        if let trial = context.trial {
            text += " If the change warrants it, update its title/body with `lgtm trial update \(trial.id) --title … --body-file -`."
        }
        return text
    }

    /// Overrides the local-pr skill's habit of fixing what a comment points at.
    private static let readOnlyInstructions =
        "This review is read-only: answer the comments, but don't edit files, commit or push, even where a comment "
        + "points at something to fix. Say what you would change instead."

    private static func replyInstructions(for context: ReviewContext, ids: [String]) -> String {
        let list = ids.isEmpty ? "" : " (\(ids.joined(separator: ", ")))"
        return "Then answer every comment\(list), questions included, one command per comment as the local-pr skill shows: "
            + "`lgtm reply \(context.target.storageKey) --comment <id> --body-file - [--commit <sha>…]`, "
            + "or `--overall` instead of `--comment` for an overall reply."
    }

    private static func backtickRun(_ line: String) -> Int {
        var longest = 0, current = 0
        for character in line {
            current = character == "`" ? current + 1 : 0
            longest = max(longest, current)
        }
        return longest
    }
}
