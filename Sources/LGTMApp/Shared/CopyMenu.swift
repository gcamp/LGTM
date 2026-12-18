import SwiftUI

extension ProjectItem {
    /// The PR's page; a trial has one only when it mirrors a GitHub draft.
    var link: URL? {
        switch self {
        case .trial(let trial):
            guard let repo = trial.draftPRRepo, let number = trial.draftPRNumber else { return nil }
            return URL(string: "https://github.com/\(repo)/pull/\(number)")
        case .pullRequest(let pr): return pr.url
        }
    }

    var branch: String {
        switch self {
        case .trial(let trial): trial.branch
        case .pullRequest(let pr): pr.headRef
        }
    }

    /// "owner/repo#123", GitHub's own short reference.
    var reference: String? {
        switch self {
        case .trial(let trial): trial.draftPullRequest?.description
        case .pullRequest(let pr): pr.ref.description
        }
    }
}

/// What the Copy items take from one row: a review's, or a notification's, which has no branch.
struct CopyTarget {
    var link: URL?
    var branch: String?
    var reference: String?
}

extension ProjectItem {
    var copyTarget: CopyTarget { CopyTarget(link: link, branch: branch, reference: reference) }
}

extension InboxItem {
    /// The subject's page without the anchor to its latest comment, as a review's Copy Link gives.
    var copyTarget: CopyTarget {
        var page = URLComponents(url: url, resolvingAgainstBaseURL: false)
        page?.fragment = nil
        return CopyTarget(link: page?.url ?? url, reference: number.map { "\(repo)#\($0)" })
    }
}

/// Copy Link, Branch Name and Reference for one or more rows; several are copied one per line.
struct CopyMenu: View {
    let targets: [CopyTarget]
    var linkShortcut: KeyboardShortcut?

    init(items: [ProjectItem], linkShortcut: KeyboardShortcut? = nil) {
        self.init(targets: items.map(\.copyTarget), linkShortcut: linkShortcut)
    }

    init(targets: [CopyTarget], linkShortcut: KeyboardShortcut? = nil) {
        self.targets = targets
        self.linkShortcut = linkShortcut
    }

    var body: some View {
        let links = targets.compactMap(\.link)
        let branches = targets.compactMap(\.branch)
        let references = targets.compactMap(\.reference)
        Button("Copy Link", systemImage: "link") { Pasteboard.copy(links.map(\.absoluteString).joined(separator: "\n")) }
            .keyboardShortcut(linkShortcut)
            .disabled(links.isEmpty)
        Button(branches.count > 1 ? "Copy Branch Names" : "Copy Branch Name", systemImage: "arrow.triangle.branch") {
            Pasteboard.copy(branches.joined(separator: "\n"))
        }
        .disabled(branches.isEmpty)
        Button(references.count == 1 ? "Copy \(references[0])" : "Copy References", systemImage: "number") {
            Pasteboard.copy(references.joined(separator: "\n"))
        }
        .disabled(references.isEmpty)
    }
}
