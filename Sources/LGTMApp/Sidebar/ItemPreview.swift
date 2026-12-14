import SwiftUI

/// What a sidebar row truncates or leaves out, shown in a popover after the pointer rests on it.
struct ItemPreview: View {
    @Environment(AppStore.self) private var store
    let item: ProjectItem

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(item.title).font(.headline).fixedSize(horizontal: false, vertical: true)
            Text(location).foregroundStyle(.secondary)
            Label {
                Text("\(item.branch) → \(base)").font(.callout.monospaced()).lineLimit(2).truncationMode(.middle)
            } icon: {
                Image(systemName: "arrow.triangle.branch")
            }
            ForEach(facts, id: \.text) { fact in
                Label(fact.text, systemImage: fact.symbol).foregroundStyle(fact.color)
            }
            if let project = store.project(for: item.target) {
                Label(project.name, systemImage: "folder").foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .padding(14)
        .frame(width: 320, alignment: .leading)
    }

    private struct Fact {
        var text: String
        var symbol: String
        var color: Color = .secondary
    }

    private var location: String {
        switch item {
        case .trial(let trial):
            let repo = URL(fileURLWithPath: trial.repoPath).lastPathComponent
            return trial.draftPRNumber.map { "\(repo) · local trial of #\($0)" } ?? "\(repo) · local trial"
        case .pullRequest(let pr): return "\(pr.repo) #\(pr.number)"
        }
    }

    private var base: String {
        switch item {
        case .trial(let trial): trial.baseRef
        case .pullRequest(let pr): pr.baseRef ?? "base"
        }
    }

    private var facts: [Fact] {
        var facts: [Fact] = []
        switch item {
        case .trial(let trial):
            facts.append(Fact(text: trial.createdAt.shortAge, symbol: "clock"))
        case .pullRequest(let pr):
            if pr.isDraft { facts.append(Fact(text: "Draft", symbol: "pencil.circle")) }
            if pr.section != .draft {
                facts.append(Fact(text: pr.handled ? "\(pr.section.title), handled" : pr.section.title, symbol: "circle.fill",
                                  color: pr.needsAttention ? Glyph(section: pr.section).color : .secondary))
            }
            if pr.checksFailed && pr.section != .ciFailing {
                facts.append(Fact(text: "CI failing", symbol: "xmark.circle", color: .red))
            }
            if pr.hasConflicts { facts.append(Fact(text: "Merge conflicts", symbol: "exclamationmark.triangle", color: .orange)) }
            if pr.isBehind { facts.append(Fact(text: "Behind its base", symbol: "arrow.down.circle")) }
            facts.append(Fact(text: pr.updatedAt.shortAge, symbol: "clock"))
        }
        return facts
    }
}
