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
        case .trial(let trial):
            guard let repo = trial.draftPRRepo, let number = trial.draftPRNumber else { return nil }
            return "\(repo)#\(number)"
        case .pullRequest(let pr): return "\(pr.repo)#\(pr.number)"
        }
    }
}

/// Copy Link, Branch Name and Reference for one or more rows; several are copied one per line.
struct CopyMenu: View {
    let items: [ProjectItem]
    var linkShortcut: KeyboardShortcut?

    var body: some View {
        let links = items.compactMap(\.link)
        let references = items.compactMap(\.reference)
        Button("Copy Link", systemImage: "link") { Pasteboard.copy(links.map(\.absoluteString).joined(separator: "\n")) }
            .keyboardShortcut(linkShortcut)
            .disabled(links.isEmpty)
        Button(items.count > 1 ? "Copy Branch Names" : "Copy Branch Name", systemImage: "arrow.triangle.branch") {
            Pasteboard.copy(items.map(\.branch).joined(separator: "\n"))
        }
        .disabled(items.isEmpty)
        Button(references.count == 1 ? "Copy \(references[0])" : "Copy References", systemImage: "number") {
            Pasteboard.copy(references.joined(separator: "\n"))
        }
        .disabled(references.isEmpty)
    }
}
