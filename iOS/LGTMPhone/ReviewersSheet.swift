import LGTMSync
import SwiftUI

/// Who is asked to review and who to add, as in the Mac's inspector. Changes are queued for the Mac to run.
struct ReviewersSheet: View {
    @Environment(PhoneModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let session: ReviewSession
    @State private var query = ""
    @State private var people: RemotePeople?
    @State private var removing: ReviewerEntry?

    var body: some View {
        NavigationStack {
            Group {
                if let reviewers = session.reviewers {
                    list(reviewers, changes: session.reviewerChanges)
                } else {
                    ContentUnavailableView(
                        "Can't Change Reviewers", systemImage: "person.2.slash",
                        description: Text("This review no longer takes reviewers."))
                }
            }
            .navigationTitle("Reviewers")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .task(id: session.reviewers?.repo) { await loadPeople() }
    }

    private func list(_ reviewers: RemoteReviewers, changes: [ReviewerChange]) -> some View {
        let entries = reviewers.entries(changes: changes)
        let candidates = reviewers.candidates(query: query, people: people, changes: changes)
        let searching = !query.trimmingCharacters(in: .whitespaces).isEmpty
        return List {
            if !searching {
                Section {
                    if entries.isEmpty { Text("No reviewers").foregroundStyle(.secondary) }
                    ForEach(entries) { entry in row(entry) }
                } footer: {
                    if entries.contains(where: { $0.status == .held }) {
                        Text("Will be requested when published. GitHub doesn't notify reviewers of a draft.")
                    }
                }
            }
            candidateSection("Suggested", candidates.filter { $0.source != .search })
            candidateSection("People and teams", candidates.filter { $0.source == .search })
            if candidates.isEmpty {
                Text(emptyText(reviewers, searching: searching)).foregroundStyle(.secondary)
            }
        }
        .searchable(
            text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search people and teams")
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .confirmationDialog(
            "Remove the review request for \(removing?.actor.login ?? "")?", isPresented: isRemoving, titleVisibility: .visible,
            presenting: removing
        ) { entry in
            Button("Remove Request", role: .destructive) { remove(entry) }
        } message: { _ in
            Text("They are no longer asked to review this pull request on GitHub.")
        }
    }

    private func row(_ entry: ReviewerEntry) -> some View {
        ReviewerRow(entry: entry)
            .swipeActions(edge: .trailing) { controls(entry) }
            .contextMenu { controls(entry) }
    }

    /// The one change the reviewer allows. A held pick was never sent, so forgetting it needs no confirmation.
    @ViewBuilder private func controls(_ entry: ReviewerEntry) -> some View {
        if entry.canRemove {
            Button(entry.status == .held ? "Don't Request" : "Remove Request", systemImage: "xmark") {
                if entry.status == .held { remove(entry) } else { removing = entry }
            }
            .tint(.red)
        }
        if entry.canRerequest {
            Button("Re-request Review", systemImage: "arrow.clockwise") {
                session.queue(.reviewer(.rerequest(entry.actor.login)))
            }
            .tint(.orange)
        }
    }

    @ViewBuilder private func candidateSection(_ title: String, _ candidates: [ReviewerCandidate]) -> some View {
        if !candidates.isEmpty {
            Section(title) {
                ForEach(candidates) { candidate in
                    Button {
                        session.queue(.reviewer(.add(candidate.actor)))
                        query = ""
                    } label: {
                        CandidateRow(candidate: candidate)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Adds them as a reviewer")
                }
            }
        }
    }

    private func emptyText(_ reviewers: RemoteReviewers, searching: Bool) -> String {
        if searching && people == nil {
            return reviewers.repo == nil ? "This trial has no GitHub repo to search." : "The Mac hasn't sent this repo's people yet."
        }
        return searching ? "No one matches “\(query)”." : "No suggestions. Type a name to search."
    }

    private func remove(_ entry: ReviewerEntry) {
        session.queue(.reviewer(.remove(entry.actor.login)))
    }

    private func loadPeople() async {
        guard let repo = session.reviewers?.repo else { return }
        people = await model.cachedPeople(repo)
        people = await model.loadPeople(repo) ?? people
    }

    private var isRemoving: Binding<Bool> {
        Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })
    }
}

private struct ReviewerRow: View {
    let entry: ReviewerEntry

    var body: some View {
        HStack(spacing: 12) {
            ReviewerAvatar(url: entry.actor.avatarURL, isTeam: entry.isTeam)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.actor.login).lineLimit(1).truncationMode(.middle)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if entry.isPending {
                ProgressView()
            } else {
                Image(systemName: entry.status.symbol).foregroundStyle(color).accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        if entry.isPending { return "Waiting for the Mac" }
        return entry.actor.isBot ? "Bot · \(entry.status.title)" : entry.status.title
    }

    private var color: Color {
        switch entry.status {
        case .requested: .orange
        case .reviewed("APPROVED"): .green
        case .reviewed("CHANGES_REQUESTED"): .red
        case .held, .reviewed: .secondary
        }
    }
}

private struct CandidateRow: View {
    let candidate: ReviewerCandidate

    var body: some View {
        HStack(spacing: 12) {
            ReviewerAvatar(url: candidate.avatarURL, isTeam: candidate.isTeam)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(candidate.login).lineLimit(1)
                    if let name = candidate.name, name != candidate.login {
                        Text(name).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                if let reason = candidate.reason {
                    Label(reason, systemImage: candidate.symbol).labelStyle(.tight).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 4)
            Image(systemName: "plus.circle.fill").foregroundStyle(.tint).accessibilityHidden(true)
        }
        .contentShape(.rect)
    }
}

private struct ReviewerAvatar: View {
    let url: String?
    let isTeam: Bool

    var body: some View {
        AsyncImage(url: url.flatMap(URL.init(string:))) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else {
                Image(systemName: isTeam ? "person.2.fill" : "person.fill")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
                    .background(.quaternary)
            }
        }
        .frame(width: 32, height: 32)
        .clipShape(.circle)
        .accessibilityHidden(true)
    }
}
