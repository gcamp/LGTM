import Foundation

/// A submodule `.gitmodules` declares: its name, which names its git dir under `modules/`, and its checkout path.
struct SubmoduleEntry: Hashable, Sendable {
    var name: String
    var path: String
}

/// Fills a new worktree's submodules from the clone's own submodule repos, so none is cloned again from scratch.
enum WorktreeSubmodules {
    static let listCommand = ["git", "config", "-z", "-f", ".gitmodules", "--get-regexp", #"^submodule\..*\.path$"#]
    /// Clones at once; each one still asks the remote for what the clone lacks.
    static let parallelism = 6

    /// `listCommand`'s output: NUL-separated "submodule.<name>.path\n<path>" records.
    static func parse(_ output: String) -> [SubmoduleEntry] {
        output.split(separator: "\0").compactMap { record in
            let parts = record.split(separator: "\n", maxSplits: 1)
            guard parts.count == 2, parts[0].hasPrefix("submodule."), parts[0].hasSuffix(".path") else { return nil }
            let name = parts[0].dropFirst("submodule.".count).dropLast(".path".count)
            return SubmoduleEntry(name: String(name), path: String(parts[1]))
        }
    }

    /// One `git submodule update` per submodule the clone has a repo for under `modules`, borrowing its objects.
    static func updateCommands(_ entries: [SubmoduleEntry], modules: URL) -> [[String]] {
        entries.compactMap { entry in
            let reference = modules.appendingPathComponent(entry.name).path
            guard FileManager.default.fileExists(atPath: reference + "/config") else { return nil }
            return ["git", "submodule", "update", "--reference", reference, "--", entry.path]
        }
    }

    /// Initializes the submodules the clone has cloned; the rest stay uninitialized, and failures are left to the session.
    static func fill(worktree: String, clone: String) async {
        guard FileManager.default.fileExists(atPath: worktree + "/.gitmodules"),
              let listed = try? await Shell.run(listCommand, in: worktree),
              let common = try? await Shell.run(["git", "rev-parse", "--path-format=absolute", "--git-common-dir"], in: clone)
        else { return }
        let modules = URL(fileURLWithPath: common.trimmingCharacters(in: .whitespacesAndNewlines)).appendingPathComponent("modules")
        let commands = updateCommands(parse(listed), modules: modules)
        guard !commands.isEmpty else { return }
        // Init alone writes the shared config, so it runs once before the clones run side by side.
        guard (try? await Shell.run(["git", "submodule", "init", "--"] + commands.compactMap(\.last), in: worktree)) != nil
        else { return }
        await withTaskGroup(of: Void.self) { group in
            for (index, command) in commands.enumerated() {
                if index >= parallelism { await group.next() }
                group.addTask { _ = try? await Shell.run(command, in: worktree) }
            }
        }
    }
}
