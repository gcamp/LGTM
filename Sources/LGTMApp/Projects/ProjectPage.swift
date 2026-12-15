import SwiftUI

/// A project's page: its name, the NOTES.md sessions share, the sessions that worked on it and its items.
struct ProjectPage: View {
    @Environment(AppStore.self) private var store
    @Environment(ProjectStore.self) private var projects
    @Environment(ReviewHub.self) private var hub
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
            TextField("Project name", text: $name)
                .textFieldStyle(.plain)
                .font(.largeTitle.weight(.semibold))
                .onSubmit { projects.rename(projectId, to: name) }
            HStack(spacing: 6) {
                Text(project.id).font(.caption.monospaced())
                Text("·")
                Text("created \(project.createdAt.formatted(date: .abbreviated, time: .omitted))")
                if project.archived {
                    Text("·")
                    Label("Archived", systemImage: "archivebox")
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
                MarkdownView(markdown: notes)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.background.secondary, in: .rect(cornerRadius: 8))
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
                .foregroundStyle(live == nil ? Color.secondary : .green)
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
            sessionError = String(describing: error)
        }
    }

    // MARK: - Items

    private func itemsSection(_ group: ProjectGroup) -> some View {
        LazyVStack(alignment: .leading, spacing: 8) {
            Text("Pull Requests and Trials").font(.title2.weight(.semibold))
            if group.items.isEmpty {
                Text("Nothing open.").foregroundStyle(.secondary)
            }
            ForEach(group.items) { item in
                ItemRow(item: item)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.background.secondary, in: .rect(cornerRadius: 8))
                    .contentShape(.rect)
                    .onTapGesture { hub.selection = item.target }
                    .contextMenu { QuickActionMenu(target: item.target) }
            }
        }
    }

    /// Merged in the last two weeks, matched to the project the way open PRs are.
    @ViewBuilder private func mergedSection(_ project: Project) -> some View {
        let merged = recentMerges.filter {
            ProjectMembership.project(
                forPullRequest: $0.pr.draftKey, creator: store.sessionIndex.creator(of: $0.pr), in: store.projects)?.id == project.id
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

/// Renders the block structure NOTES.md uses (headings, lists, code, quotes, paragraphs) with inline markdown inside.
struct MarkdownView: View {
    let markdown: String

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 8) {
            ForEach(Array(MarkdownCache.blocks(markdown).enumerated()), id: \.offset) { _, block in
                view(for: block)
            }
        }
        .textSelection(.enabled)
    }

    @ViewBuilder private func view(for block: MarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let text):
            Text(MarkdownCache.inline(text))
                .font(level == 1 ? .title2.weight(.semibold) : level == 2 ? .title3.weight(.semibold) : .headline)
                .padding(.top, level <= 2 ? 6 : 2)
        case .paragraph(let text):
            Text(MarkdownCache.inline(text))
        case .bullet(let indent, let marker, let text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(marker).foregroundStyle(.secondary)
                Text(MarkdownCache.inline(text))
            }
            .padding(.leading, CGFloat(indent) * 16)
        case .quote(let text):
            Text(MarkdownCache.inline(text))
                .foregroundStyle(.secondary)
                .padding(.leading, 10)
                .overlay(alignment: .leading) { Rectangle().fill(.quaternary).frame(width: 3) }
        case .code(let text):
            Text(text)
                .font(.callout.monospaced())
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
        case .rule:
            Divider()
        }
    }
}

/// Parsed notes and inline markdown by their text, so a page opened again doesn't parse them again.
@MainActor
enum MarkdownCache {
    private static var documents: [String: [MarkdownBlock]] = [:]
    private static var inlines: [String: AttributedString] = [:]
    private static let limit = 4000

    static func blocks(_ markdown: String) -> [MarkdownBlock] {
        if let blocks = documents[markdown] { return blocks }
        if documents.count >= limit / 100 { documents = [:] }
        let blocks = MarkdownBlock.parse(markdown)
        documents[markdown] = blocks
        return blocks
    }

    static func inline(_ text: String) -> AttributedString {
        if let string = inlines[text] { return string }
        if inlines.count >= limit { inlines = [:] }
        let string = AttributedString(inlineMarkdown: text)
        inlines[text] = string
        return string
    }
}

enum MarkdownBlock: Hashable {
    case heading(Int, String)
    case paragraph(String)
    case bullet(indent: Int, marker: String, String)
    case quote(String)
    case code(String)
    case rule

    static func parse(_ markdown: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        var code: [String]?
        for rawLine in markdown.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") {
                if let open = code {
                    blocks.append(.code(open.joined(separator: "\n")))
                    code = nil
                } else {
                    flush(&paragraph, into: &blocks)
                    code = []
                }
                continue
            }
            if code != nil {
                code?.append(rawLine)
                continue
            }
            if let block = singleLineBlock(rawLine, trimmed: line) {
                flush(&paragraph, into: &blocks)
                if let block { blocks.append(block) }
            } else {
                paragraph.append(line)
            }
        }
        if let code { blocks.append(.code(code.joined(separator: "\n"))) }
        flush(&paragraph, into: &blocks)
        return blocks
    }

    /// A line that stands as its own block; `.some(nil)` for a blank line, which only ends a paragraph.
    private static func singleLineBlock(_ raw: String, trimmed line: String) -> MarkdownBlock?? {
        if line.isEmpty { return .some(nil) }
        if let match = line.firstMatch(of: /^(#{1,6})\s+(.*)$/) { return .heading(match.1.count, String(match.2)) }
        if line == "---" || line == "***" { return .rule }
        if line.hasPrefix(">") { return .quote(String(line.dropFirst()).trimmingCharacters(in: .whitespaces)) }
        let indent = raw.prefix { $0 == " " }.count / 2
        if let match = line.firstMatch(of: /^[-*+]\s+(.*)$/) { return .bullet(indent: indent, marker: "•", String(match.1)) }
        if let match = line.firstMatch(of: /^(\d+[.)])\s+(.*)$/) { return .bullet(indent: indent, marker: String(match.1), String(match.2)) }
        return nil
    }

    private static func flush(_ paragraph: inout [String], into blocks: inout [MarkdownBlock]) {
        guard !paragraph.isEmpty else { return }
        blocks.append(.paragraph(paragraph.joined(separator: " ")))
        paragraph = []
    }
}
