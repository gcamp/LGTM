import LGTMSync
import SwiftUI

/// The project a New Thread window opens on.
struct ProjectThreadRequest: Codable, Hashable, Identifiable {
    var project: ProjectID
    var id: String { "project-thread-\(project)" }
}

extension OpenWindowAction {
    @MainActor func newThread(in project: ProjectID) {
        callAsFunction(id: ProjectThreadWindow.id, value: ProjectThreadRequest(project: project))
        NSApp.activate()
    }
}

/// Starts a thread that knows the project: its notes, its open PRs and trials, and what the user asks. Stays open until
/// it starts, to show what failed.
struct ProjectThreadWindow: View {
    static let id = "project-thread"

    @Environment(AppStore.self) private var store
    @Environment(ProjectStore.self) private var projects
    @Environment(QuickActionRunner.self) private var quickActions
    @Environment(\.dismiss) private var dismiss
    let request: ProjectThreadRequest
    @State private var instructions = ""
    /// Read when the window opens and after the scan, not on each keystroke.
    @State private var checkouts: ThreadCheckouts?
    /// The path the user picked; the project's preferred one until then.
    @State private var picked: String?
    @State private var isStarting = false
    @State private var problem: String?

    var body: some View {
        let checkout = checkouts?.checkout(at: picked) ?? checkouts?.preferred
        VStack(alignment: .leading, spacing: 12) {
            Label(projects.project(request.project)?.name ?? "No such project", systemImage: "folder").font(.headline)
            if let checkouts {
                Text("Claude starts with the project's notes and its open pull requests and trials.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                picker(checkouts, selected: checkout)
                Text("What should Claude do?")
                TextEditor(text: $instructions)
                    .font(.body)
                    .frame(height: 120)
                    .border(.separator)
                    .disabled(isStarting)
            }
            if let problem {
                Text(problem).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if isStarting { ProgressView("Starting Claude…").controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isStarting)
                Button("Start Claude") { start(at: checkout) }
                    .keyboardShortcut(.defaultAction)
                    .commandReturn { start(at: checkout) }
                    .disabled(isStarting || checkout == nil || instructions.allSatisfy(\.isWhitespace))
            }
        }
        .padding(20)
        .frame(width: 480)
        .navigationTitle(QuickAction.newThread.title)
        .onAppear { checkouts = group.map(projects.threadCheckouts) }
        .task {
            await projects.refreshCheckouts()
            checkouts = group.map(projects.threadCheckouts)
        }
    }

    private var group: ProjectGroup? { store.allProjects.groups.first { $0.id == request.project } }

    private func picker(_ checkouts: ThreadCheckouts, selected: Checkout?) -> some View {
        Picker("Repository", selection: Binding(get: { selected?.path }, set: { picked = $0 })) {
            if selected == nil { Text("Choose…").tag(String?.none) }
            ForEach(checkouts.own) { Text($0.name).tag(Optional($0.path)) }
            if !checkouts.others.isEmpty {
                Section("Other Repositories") {
                    ForEach(checkouts.others) { Text($0.name).tag(Optional($0.path)) }
                }
            }
        }
        .disabled(isStarting)
    }

    private func start(at checkout: Checkout?) {
        guard let group, let checkout else { return }
        problem = nil
        isStarting = true
        Task {
            do {
                try await quickActions.startThread(in: group, at: checkout, instructions: instructions)
                dismiss()
            } catch {
                problem = "Claude didn't start: \(error.userMessage)"
            }
            isStarting = false
        }
    }
}
