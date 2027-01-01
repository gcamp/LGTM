import SwiftUI

/// A project's page: its name, the NOTES.md sessions share, the sessions that worked on it and its items.
struct ProjectPage: View {
    @Environment(AppStore.self) private var store
    @Environment(ProjectStore.self) private var projects
    @Environment(ReviewHub.self) private var hub
    @Environment(\.openWindow) private var openWindow
    let projectId: ProjectID
    @State private var name = ""
    @State private var draft = ""
    @State private var isEditing = false
    @State private var sessionError: String?
    /// The listed sessions T3 runs, read once off the main actor.
    @State private var t3Sessions: Set<String> = []
    @State private var recentMerges: [MergedPR] = []

    var body: some View {
        if let group = projects.group(projectId) {
            ScrollView {
                // Lazy stacks lay out only what is on screen; long notes made switching projects slow.
                LazyVStack(alignment: .leading, spacing: 22) {
                    header(group.project)
                    notesSection
                    sessionsSection(group)
                    itemsSection(group)
                    mergedSection(group.project)
                }
                .padding(24)
                .frame(maxWidth: 900, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationSubtitle(projects.notesURL(for: projectId).path)
            .onAppear { name = group.project.name }
            .task { recentMerges = await RecentMerges.load() }
            .onChange(of: group.project.name) { _, new in name = new }
            .alert(AppName.display, isPresented: errorBinding) {
                Button("OK") { sessionError = nil }
            } message: {
                Text(sessionError ?? "")
            }
        } else {
            ContentUnavailableView("No such project", systemImage: "folder.badge.questionmark")
        }
    }

    private func header(_ project: Project) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                TextField("Project name", text: $name)
                    .textFieldStyle(.plain)
                    .font(.largeTitle.weight(.semibold))
                    .onSubmit { projects.rename(projectId, to: name) }
                Button("New Thread…", systemImage: QuickAction.newThread.symbol) { openWindow.newThread(in: projectId) }
                    .help("Starts Claude with this project's notes and open reviews")
                if store.snooze(for: .project(projectId)) != nil {
                    Button("Unsnooze", systemImage: "sun.max") { store.unsnooze([.project(projectId)]) }
                } else if !project.archived {
                    Button("Snooze…", systemImage: "moon.zzz") { store.snoozePrompt = SnoozePrompt(subjects: [.project(projectId)]) }
                        .help("Puts the project and its reviews away until later (⌥⌘S)")
                }
            }
            HStack(spacing: 6) {
                Text(project.id).font(.caption.monospaced())
                Text("·")
                Text("created \(project.createdAt.formatted(date: .abbreviated, time: .omitted))")
                if project.archived {
                    Text("·")
                    Label("Archived", systemImage: "archivebox")
                }
                if let snooze = store.snooze(for: .project(projectId)) {
                    Text("·")
                    Label("Snoozed \(SnoozeFormat.wakeLabel(snooze, now: .now))", systemImage: "moon.zzz").help(snooze.note ?? "")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .onDisappear { if name != project.name { projects.rename(projectId, to: name) } }
    }

    // MARK: - Notes

    private var notes: String { projects.cachedNotes(projectId) }

    private var notesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Notes").font(.title2.weight(.semibold))
                Spacer()
                if isEditing {
                    Button("Cancel") { isEditing = false }
                    Button("Save") {
                        projects.saveNotes(projectId, draft)
                        isEditing = false
                    }
                    .keyboardShortcut("s")
                    .buttonStyle(.borderedProminent)
                } else {
                    Button("Edit") {
                        draft = notes
                        isEditing = true
                    }
                }
            }
            if isEditing {
                TextEditor(text: $draft)
                    .font(.body.monospaced())
                    .frame(minHeight: 320)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .background(.background.secondary, in: .rect(cornerRadius: 8))
            } else if notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("No notes yet. Sessions working on this project keep decisions, measurements and open questions here.")
                    .foregroundStyle(.secondary)
            } else {
                MarkdownView(markdown: notes, id: projectId)
            }
        }
    }

    // MARK: - Sessions

    private func sessionsSection(_ group: ProjectGroup) -> some View {
        let sessions = sessionIds(group)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Sessions").font(.title2.weight(.semibold))
            if sessions.isEmpty {
                Text("No Claude session recorded.").foregroundStyle(.secondary)
            }
            ForEach(sessions, id: \.self) { sessionId in
                sessionRow(sessionId)
            }
        }
        .task(id: sessions) { t3Sessions = await T3SessionMap.t3Sessions(among: sessions) }
    }

    /// The project's sessions, then those that made its items.
    private func sessionIds(_ group: ProjectGroup) -> [String] {
        var ids = group.project.sessionIds
        for item in group.items {
            if let session = ProjectMembership.session(of: item, index: store.sessionIndex), !ids.contains(session) {
                ids.append(session)
            }
        }
        return ids
    }

    private func sessionRow(_ sessionId: String) -> some View {
        let live = hub.liveSessions.first { $0.sessionId == sessionId }
        let app: AgentApp = t3Sessions.contains(sessionId) ? .t3 : .claude
        return HStack(spacing: 8) {
            Image(systemName: live == nil ? "bubble.left" : "bubble.left.fill")
                .foregroundStyle(live == nil ? Color.secondary : .statusGreen)
            VStack(alignment: .leading, spacing: 2) {
                Text(store.sessionIndex.titles[sessionId] ?? live?.name ?? "Session \(sessionId.prefix(8))")
                Text(live.map { "Running\($0.status.map { ", \($0)" } ?? "")" } ?? "Not running")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if live?.status != "busy" || app == .t3 {
                Button(app.openTitle) { Task { await showInAgentApp(sessionId) } }
                    .help(app.openHelp)
                    .controlSize(.small)
            }
        }
        .padding(.vertical, 2)
    }

    private func showInAgentApp(_ sessionId: String) async {
        do {
            try await SessionOpener.open(sessionId: sessionId)
        } catch {
            sessionError = error.userMessage
        }
    }

    // MARK: - Items

    private func itemsSection(_ group: ProjectGroup) -> some View {
        LazyVStack(alignment: .leading, spacing: 8) {
            Text("Pull Requests and Trials").font(.title2.weight(.semibold))
            if group.items.isEmpty {
                Text("Nothing open.").foregroundStyle(.secondary)
            }
            let rows = ReviewGroup.rows([group.items], groups: group.reviewGroups) { $0.member.key }[0]
            ForEach(rows) { row in
                switch row {
                case .item(let item): card(item)
                case .group(let reviewGroup, let items):
                    VStack(alignment: .leading, spacing: 8) {
                        ReviewGroupHeader(group: reviewGroup)
                            .contentShape(.rect)
                            .onTapGesture { hub.navigation.selectedItems = [.group(reviewGroup.id)] }
                        ForEach(items) { card($0).padding(.leading, 24) }
                    }
                }
            }
        }
    }

    private func card(_ item: ProjectItem) -> some View {
        ReviewCard(item: item).contextMenu { QuickActionMenu(target: item.target) }
    }

    /// Merged in the last two weeks, matched to the project the way open PRs are.
    @ViewBuilder private func mergedSection(_ project: Project) -> some View {
        let merged = recentMerges.filter {
            ProjectMembership.project(
                forPullRequest: $0.pr.id, creator: store.sessionIndex.creator(of: $0.pr), in: store.projects)?.id == project.id
        }
        if !merged.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Merged").font(.title2.weight(.semibold))
                ForEach(merged) { item in
                    MergedRow(item: item)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.background.secondary, in: .rect(cornerRadius: 8))
                        .contentShape(.rect)
                        .onTapGesture { NSWorkspace.shared.open(item.pr.url) }
                        .help("Open on GitHub")
                }
            }
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { sessionError != nil }, set: { if !$0 { sessionError = nil } })
    }
}

private struct MergedRow: View {
    let item: MergedPR

    var body: some View {
        HStack(spacing: 8) {
            GlyphImage(Octicon.gitMerge.symbol).foregroundStyle(.purple)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.pr.title).lineLimit(1)
                Text(verbatim: "\(item.pr.id) · merged \(item.mergedAt.formatted(.relative(presentation: .named)))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
