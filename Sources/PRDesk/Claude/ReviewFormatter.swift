import Foundation

/// Turns a review into the single message Claude receives.
enum ReviewFormatter {
    static func message(for context: ReviewContext, overall: String, comments: [ReviewComment]) -> String {
        // Live delivery arrives as a message from another session, so say whose review this is.
        var sections: [String] = [
            "Review from PRDesk of `\(context.branch)` — \(context.title)\n"
                + "This is \(reviewer)'s own review, sent from their PRDesk review app. Please address it.",
        ]
        let overallText = overall.trimmingCharacters(in: .whitespacesAndNewlines)
        if !overallText.isEmpty { sections.append(overallText) }
        for (index, comment) in comments.enumerated() {
            sections.append(format(comment, number: index + 1))
        }
        sections.append(instructions(for: context))
        return sections.joined(separator: "\n\n")
    }

    private static var reviewer: String {
        let name = NSFullUserName()
        return name.isEmpty ? "the user" : name
    }

    private static func format(_ comment: ReviewComment, number: Int) -> String {
        var parts = ["\(number). \(comment.location)"]
        if !comment.lines.isEmpty {
            let longestTicks = comment.lines.map(backtickRun).max() ?? 0
            let fence = String(repeating: "`", count: max(3, longestTicks + 1))
            parts.append("\(fence)diff\n\(comment.lines.joined(separator: "\n"))\n\(fence)")
        }
        parts.append(comment.text.trimmingCharacters(in: .whitespacesAndNewlines))
        return parts.joined(separator: "\n")
    }

    private static func instructions(for context: ReviewContext) -> String {
        if let pullRequest = context.pullRequest {
            return "Address each comment with new commits on `\(context.branch)` and push them with a plain `git push` "
                + "(never amend, rebase or force-push). If the change warrants it, update the title/body of "
                + "PR #\(pullRequest.number) with `gh pr edit`."
        }
        var text = "Address each comment with new commits on `\(context.branch)` (never amend, rebase or force-push; don't push)."
        if let registryPath = context.registryPath {
            text += " If the change warrants it, update `title`/`body` in \(registryPath)."
        }
        return text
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
