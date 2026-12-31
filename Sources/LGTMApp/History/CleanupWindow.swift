import SwiftUI

struct CleanupWorktree: Identifiable, Sendable {
    let clone: String
    let entry: WorktreeEntry
    let bytes: Int64?
    let date: Date?
    let warning: String?
    var id: String { entry.path }
    var name: String { URL(fileURLWithPath: clone).lastPathComponent }
    var size: String { bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "Unknown size" }

    static func managed(_ entry: WorktreeEntry, clone: String) -> Bool {
        let url = URL(fileURLWithPath: entry.path)
        return url.deletingLastPathComponent().path == clone + "/.claude/worktrees"
            && url.lastPathComponent.hasPrefix(WorktreePlanner.ownWorktreePrefix)
    }

    static func warning(for entry: WorktreeEntry) async -> String? {
        if entry.locked { return "Locked by Git" }
        if entry.branch == nil { return "Detached HEAD" }
        guard let status = try? await Shell.run(
            ["git", "status", "--porcelain", "--untracked-files=normal", "--ignored=matching", "--ignore-submodules=none"],
            in: entry.path) else { return "Couldn’t check Git status" }
        if status.isEmpty { return nil }
        return status.split(separator: "\n").allSatisfy { $0.hasPrefix("!!") }
            ? "Contains ignored files" : "Uncommitted or untracked files"
    }

    @concurrent static func scan(_ clones: Set<String>) async -> ([Self], Int) {
        var rows: [Self] = []
        var failed = 0
        for clone in clones.sorted() {
            guard let state = try? await Worktrees.read(clone: clone) else { failed += 1; continue }
            for entry in state.worktrees.dropFirst() where managed(entry, clone: clone) {
                if Task.isCancelled { return ([], 0) }
                let usage = try? await Shell.run(["du", "-sk", entry.path])
                let stamp = try? await Shell.run(["git", "log", "-1", "--format=%ct"], in: entry.path)
                let bytes = usage?.split(whereSeparator: \.isWhitespace).first.flatMap { Int64($0) }.map { $0 * 1024 }
                let date = stamp.flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                    .map(Date.init(timeIntervalSince1970:))
                rows.append(Self(clone: clone, entry: entry, bytes: bytes, date: date, warning: await warning(for: entry)))
            }
        }
        return (rows.sorted { ($0.bytes ?? 0) > ($1.bytes ?? 0) }, failed)
    }

    @MainActor static func remove(_ rows: [Self], requiredHead: String? = nil, protected: (Self) -> Bool) async -> [String] {
        var failures: [String] = []
        for row in rows {
            do {
                guard try await row.stillRemovable(requiredHead: requiredHead), !protected(row) else {
                    failures.append("\(row.id) changed or is in use.")
                    continue
                }
                try await Worktrees.remove(worktree: row.id, branch: nil, in: row.clone)
            } catch {
                failures.append("\(row.id) — \(error)")
            }
        }
        return failures
    }

    func stillRemovable(requiredHead: String? = nil) async throws -> Bool {
        let state = try await Worktrees.read(clone: clone)
        guard Self.managed(entry, clone: clone), state.worktrees.dropFirst().contains(entry) else { return false }
        if let requiredHead {
            let head = try await Shell.run(["git", "rev-parse", "HEAD"], in: id)
            guard head.trimmingCharacters(in: .whitespacesAndNewlines) == requiredHead else { return false }
        }
        return await Self.warning(for: entry) == nil
    }
}

struct CleanupBranch: Identifiable, Sendable {
    let clone: String
    let name: String
    let date: Date
    var id: String { clone + "\t" + name }

    @concurrent static func list(_ clones: Set<String>) async -> ([Self], Int) {
        var result: [Self] = []
        var failures = 0
        for clone in clones {
            let format = "--format=%(committerdate:unix)%09%(refname:strip=2)%09%(worktreepath)"
            guard let output = try? await Shell.run(["git", "for-each-ref", format, "refs/heads/"], in: clone)
            else { failures += 1; continue }
            for line in output.split(separator: "\n") {
                let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
                guard fields.count == 3, fields[2].isEmpty, let time = Double(fields[0]) else { continue }
                result.append(Self(clone: clone, name: String(fields[1]), date: Date(timeIntervalSince1970: time)))
            }
        }
        return (result.sorted { $0.date < $1.date }, failures)
    }
}

struct CleanupWindow: View {
    static let id = "cleanup"
    private enum Category: String, CaseIterable { case worktrees = "Worktrees", trials = "Trials", branches = "Branches" }
    @State private var category = Category.worktrees
    @State private var branches: [CleanupBranch] = []
    @State private var branchFailures = 0
    @Environment(ReviewHub.self) private var hub
    @Environment(AppStore.self) private var store
    @Environment(QuickActionRunner.self) private var runner
    @State private var rows: [CleanupWorktree] = []
    @State private var failed = 0
    @State private var busy = false
    @State private var pending: [CleanupWorktree]?
    @State private var error: String?
    @State private var query = ""

    private func reason(_ row: CleanupWorktree) -> String? {
        if store.localTrials.contains(where: { FilePaths.canonical($0.worktreePath) == row.id }) { return "Registered trial" }
        if runner.runs.contains(where: { $0.isActive && FilePaths.canonical($0.directory) == row.id }) { return "Active quick action" }
        return row.warning
    }

    var body: some View {
        let matches = rows.filter { query.isEmpty || $0.id.localizedCaseInsensitiveContains(query)
            || ($0.entry.branch ?? "").localizedCaseInsensitiveContains(query) }
        VStack(alignment: .leading, spacing: 8) {
            Picker("Show", selection: $category) {
                ForEach(Category.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
            if category == .trials {
                Text("Registered trials, oldest first. Open a trial to review it before deciding whether to discard it.")
                let trials = store.localTrials.filter { query.isEmpty || ($0.title + " " + $0.branch).localizedCaseInsensitiveContains(query) }
                    .sorted { $0.createdAt < $1.createdAt }
                List(trials) { trial in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(trial.title).font(.headline)
                            Text(trial.branch).textSelection(.enabled)
                            Text("Created \(trial.createdAt, style: .date)").foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Review") { hub.navigation.visit(.trial(trial.id)); MainWindowOpener.open() }
                    }.padding(.vertical, 4)
                }.overlay { if trials.isEmpty { Text("No matching trials") } }
            } else if category == .branches {
                Text("Local branches with no checkout, oldest commit first. Some may have unpushed changes.")
                if branchFailures > 0 { Text("Couldn’t read branches in \(branchFailures) repositories.").foregroundStyle(.orange) }
                let visible = branches.filter { query.isEmpty || $0.id.localizedCaseInsensitiveContains(query) }
                List(visible) { branch in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(branch.name).font(.headline).textSelection(.enabled)
                            Text(branch.clone).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        Text(branch.date, style: .date)
                        Button("Show in Finder") { NSWorkspace.shared.open(URL(fileURLWithPath: branch.clone)) }
                    }.padding(.vertical, 4)
                }.overlay { if visible.isEmpty { Text("No matching branches") } }
            } else {
                Text("LGTM worktrees").font(.title2.bold())
                Text("Scans known repositories when opened. Removing a checkout keeps the branch and its commits.")
                    .foregroundStyle(.secondary)
                if failed > 0 { Text("Couldn’t scan \(failed) repositories.").foregroundStyle(.orange) }
                if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                List {
                    ForEach([false, true], id: \.self) { protected in
                        let items = matches.filter { (reason($0) != nil) == protected }
                        if !items.isEmpty {
                            Section {
                                ForEach(items) { row in
                                    HStack {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(row.name + " · " + (row.entry.branch ?? "Detached")).font(.headline)
                                            Text(row.id).lineLimit(1).truncationMode(.middle).help(row.id)
                                            HStack {
                                                Text(row.size)
                                                if let date = row.date { Text("Last commit \(date, style: .relative) ago") }
                                                if let reason = reason(row) { Label(reason, systemImage: "lock") }
                                            }.font(.caption)
                                        }
                                        Spacer()
                                        Button("Show in Finder", systemImage: "folder") {
                                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: row.id)])
                                        }.labelStyle(.iconOnly).help("Show in Finder")
                                        if !protected { Button("Remove…") { pending = [row] } }
                                    }.padding(.vertical, 6).buttonStyle(.bordered)
                                }
                            } header: {
                                HStack {
                                    Text(protected ? "Protected" : "Available for removal")
                                    Spacer()
                                    if !protected && items.count > 1 {
                                        Button(query.isEmpty ? "Remove All…" : "Remove All Matching…") {
                                            pending = items
                                        }.buttonStyle(.bordered)
                                    }
                                }
                            }
                        }
                    }
                }
                .overlay {
                    if busy { ProgressView() }
                    else if matches.isEmpty { ContentUnavailableView(query.isEmpty ? "No LGTM worktrees found" : "No matches", systemImage: "folder") }
                }
            }
        }
        .padding()
        .frame(minWidth: 540, minHeight: 350)
        .searchable(text: $query)
        .toolbar {
            Button("Refresh", systemImage: "arrow.clockwise") { Task { await refresh() } }
        }
        .disabled(busy)
        .task { await refresh() }
        .alert(pending?.count == 1 ? "Remove worktree?" : "Remove \(pending?.count ?? 0) worktrees?",
               isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
               presenting: pending) { items in
            Button(items.count == 1 ? "Remove Worktree" : "Remove All", role: .destructive) {
                Task { await refresh(removing: items) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { items in
            let target = items.count == 1 ? "the checkout at \(items[0].id)" : "all \(items.count) available checkouts shown"
            Text("Delete \(target)? Make sure no other session is using them. Branches and commits will be kept.")
        }
    }

    private func refresh(removing items: [CleanupWorktree] = []) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let failures = await CleanupWorktree.remove(items) { reason($0) != nil }
        error = failures.isEmpty ? nil : "Skipped \(failures.count) of \(items.count). " + failures[0]
        let paths = Array(RepoLocator.cachedPaths().values) + store.localTrials.map(\.repoPath)
        let clones = Set(paths.map(FilePaths.canonical))
        (branches, branchFailures) = await CleanupBranch.list(clones)
        (rows, failed) = await CleanupWorktree.scan(clones)
    }
}
