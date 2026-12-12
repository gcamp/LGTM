import SwiftUI

/// What the confirmation window opens on.
struct QuickActionRequest: Codable, Hashable, Identifiable {
    var action: QuickAction
    var target: ReviewTarget

    var id: String { "\(action.rawValue)-\(target.storageKey)" }
}

/// Menu items for the quick actions available on a PR or trial, or what is already running there.
struct QuickActionMenu: View {
    @Environment(AppStore.self) private var store
    @Environment(QuickActionRunner.self) private var quickActions
    @Environment(\.openWindow) private var openWindow
    let target: ReviewTarget

    init(target: ReviewTarget) {
        self.target = target
    }

    init(pr: RemotePR) {
        target = .pullRequest(repo: pr.repo, number: pr.number)
    }

    var body: some View {
        if let run = quickActions.activeRun(for: target) {
            Button(run.action.runningLabel) {}.disabled(true)
        } else if let subject = store.quickActionSubject(for: target) {
            let inProject = quickActions.project(for: subject) != nil
            ForEach(QuickAction.allCases.filter { $0.isAvailable(for: subject, inProject: inProject) }) { action in
                Button(action.menuTitle, systemImage: action.symbol) { open(action) }
            }
        }
    }

    private func open(_ action: QuickAction) {
        openWindow(id: QuickActionWindow.id, value: QuickActionRequest(action: action, target: target))
        NSApp.activate()
    }
}

/// Confirms a quick action: gathers its context, shows the exact prompt for editing, then starts the session.
struct QuickActionWindow: View {
    static let id = "quick-action"

    @Environment(AppStore.self) private var store
    @Environment(QuickActionRunner.self) private var quickActions
    @Environment(\.dismiss) private var dismiss
    let request: QuickActionRequest
    @State private var plan: QuickActionPlan?
    @State private var loadError: String?
    @State private var instructions = ""
    @State private var prompt = ""
    @State private var isStarting = false
    @State private var startError: String?

    private var action: QuickAction { request.action }
    private var subject: QuickActionSubject? { store.quickActionSubject(for: request.target) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let subject {
                Label(action.title, systemImage: action.symbol).font(.headline)
                Text("\(subject.shortName) · \(subject.branch) · \(subject.title)").foregroundStyle(.secondary).lineLimit(2)
                content
            } else {
                Text("This PR or trial is no longer open.").foregroundStyle(.secondary)
            }
            buttons
        }
        .padding(20)
        .frame(width: 760)
        .navigationTitle("\(action.title) · \(subject?.shortName ?? "")")
        .task(id: request) { await prepare() }
        .onChange(of: instructions) { old, new in regeneratePrompt(from: old, to: new) }
    }

    @ViewBuilder private var content: some View {
        if action.takesInstructions {
            Text(action == .continueProject ? "What should Claude do next?" : "What should Claude do?")
            TextEditor(text: $instructions)
                .font(.body)
                .frame(height: 90)
                .border(.separator)
        }
        if let plan {
            Text("Prompt").font(.subheadline.weight(.semibold))
            TextEditor(text: $prompt)
                .font(.callout.monospaced())
                .frame(minHeight: 320, maxHeight: 460)
                .border(.separator)
            VStack(alignment: .leading, spacing: 3) {
                Text(directoryNote(plan.directory, clone: plan.clone))
                Text(plan.prompt.project.map { "Joins project “\($0.name)”; its notes are in the prompt." }
                    ?? "Not in a project: the run is tracked in \(AppName.display) only.")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            if let problem = plan.problem { Text(problem).font(.callout).foregroundStyle(.red) }
        } else if let loadError {
            Text(loadError).font(.callout).foregroundStyle(.red).textSelection(.enabled)
        } else {
            ProgressView(loadingMessage).controlSize(.small).frame(maxWidth: .infinity, minHeight: 120)
        }
        if let startError { Text(startError).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
    }

    private var buttons: some View {
        HStack {
            if isStarting { ProgressView().controlSize(.small) }
            Spacer()
            Button("Cancel", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Start Claude") { Task { await start() } }
                .keyboardShortcut(.defaultAction)
                .disabled(!canStart)
        }
    }

    private var canStart: Bool {
        guard let plan, plan.problem == nil, !isStarting else { return false }
        if action.takesInstructions && instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
        return !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var loadingMessage: String {
        switch action {
        case .fixCI: "Fetching the failing checks and their logs…"
        case .addressReviews: "Fetching the review threads…"
        case .updateBase, .continueProject, .custom: "Finding the checkout…"
        }
    }

    private func directoryNote(_ directory: WorkingDirectory, clone: String) -> String {
        let note = switch directory {
        case .existing(let path, _): "Works in \(path)"
        case .create(let path, let branch, let upstream):
            "Creates a worktree at \(path) \(upstream.map { "on \(branch) from origin/\($0)" } ?? "on \(branch)")"
        }
        guard directory.path != clone else { return note }
        return "\(note). Claude starts in \(clone), which it trusts, and is told to work only there."
    }

    private func prepare() async {
        guard let subject else { return }
        do {
            let plan = try await quickActions.prepare(action, on: subject)
            self.plan = plan
            prompt = plan.prompt.text(instructions: instructions)
        } catch {
            loadError = Self.describe(error)
        }
    }

    /// Follows the instructions until the user edits the prompt itself.
    private func regeneratePrompt(from old: String, to new: String) {
        guard let plan, prompt == plan.prompt.text(instructions: old) else { return }
        prompt = plan.prompt.text(instructions: new)
    }

    private func start() async {
        guard let plan else { return }
        isStarting = true
        defer { isStarting = false }
        do {
            _ = try await quickActions.start(plan, prompt: prompt)
            dismiss()
        } catch {
            startError = Self.describe(error)
        }
    }

    static func describe(_ error: Error) -> String {
        if let failure = error as? Shell.Failure { return failure.message }
        return (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }
}

/// A strip above a review while a quick action runs on it, and after it finishes until dismissed.
struct QuickActionBanner: View {
    @Environment(QuickActionRunner.self) private var quickActions
    let run: QuickActionRun
    let showLog: () -> Void
    @State private var openError: String?

    var body: some View {
        HStack(spacing: 10) {
            icon.font(.title3).frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(run.statusTitle).font(.callout.weight(.semibold))
                Text(openError ?? detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                if let sessionId = run.sessionId {
                    Button("Show in Claude App") { Task { await showInClaudeApp(sessionId) } }
                        .help("Opens the session in the Claude desktop app")
                    Button("Show Log", action: showLog)
                        .help("What Claude has been doing in the session")
                }
                if !run.isActive {
                    Button("Dismiss", systemImage: "xmark") { quickActions.dismiss(run) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                }
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(tint.opacity(0.14))
        .overlay(alignment: .bottom) { Divider() }
        .background(.bar)
    }

    @ViewBuilder private var icon: some View {
        switch run.phase {
        case .working: ProgressView().controlSize(.small)
        case .blocked: Image(systemName: "exclamationmark.bubble.fill").foregroundStyle(tint)
        case .finished: Image(systemName: "checkmark.circle.fill").foregroundStyle(tint)
        case .ended: Image(systemName: "stop.circle.fill").foregroundStyle(tint)
        }
    }

    private var detail: String {
        let started = "Started \(run.startedAt.formatted(.relative(presentation: .named))) in \(run.directory)"
        return run.phase == .blocked ? "\(started). Open it in the Claude app to answer." : started
    }

    private var tint: Color {
        switch run.phase {
        case .working: .accentColor
        case .blocked: .orange
        case .finished: .green
        case .ended: .secondary
        }
    }

    private func showInClaudeApp(_ sessionId: String) async {
        do {
            try await BackgroundSessions.showInClaudeApp(sessionId: sessionId, directory: run.sessionDirectory ?? run.directory)
            openError = nil
        } catch {
            openError = QuickActionWindow.describe(error)
        }
    }
}
