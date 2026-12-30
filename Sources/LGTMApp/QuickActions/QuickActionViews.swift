import SwiftUI

/// What the quick action window opens on.
struct QuickActionRequest: Codable, Hashable, Identifiable {
    var action: QuickAction
    var target: ReviewTarget
    /// Shows the full prompt for editing, not just the instructions field.
    var editsPrompt = false

    var id: String { "\(action.rawValue)-\(target.storageKey)\(editsPrompt ? "-prompt" : "")" }
}

extension QuickActionRunner {
    /// Starts an action that needs no input right away, or opens the window for one that does or when `editsPrompt`.
    func trigger(
        _ action: QuickAction, on target: ReviewTarget, store: AppStore, editsPrompt: Bool, openWindow: OpenWindowAction
    ) {
        guard let subject = store.quickActionSubject(for: target) else { return }
        if action.takesInstructions || editsPrompt {
            let request = QuickActionRequest(action: action, target: target, editsPrompt: editsPrompt)
            openWindow(id: QuickActionWindow.id, value: request)
            NSApp.activate()
        } else {
            launch(action, on: subject)
        }
    }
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
        target = pr.target
    }

    var body: some View {
        if let run = quickActions.activeRun(for: target) {
            Button(run.action.runningLabel) {}.disabled(true)
        } else if quickActions.isBusy(target) {
            Button("Starting…") {}.disabled(true)
        } else if let subject = store.quickActionSubject(for: target) {
            let inProject = quickActions.project(for: subject) != nil
            ForEach(QuickAction.allCases.filter { $0.isAvailable(for: subject, inProject: inProject) }) { action in
                item(action)
            }
        }
    }

    @ViewBuilder private func item(_ action: QuickAction) -> some View {
        if action.takesInstructions {
            Button(action.menuTitle, systemImage: action.symbol) { trigger(action, editsPrompt: false) }
        } else {
            Button(action.menuTitle, systemImage: action.symbol) { trigger(action, editsPrompt: false) }
                .modifierKeyAlternate(.option) {
                    Button("\(action.title) with Prompt…", systemImage: action.symbol) { trigger(action, editsPrompt: true) }
                }
        }
    }

    private func trigger(_ action: QuickAction, editsPrompt: Bool) {
        quickActions.trigger(action, on: target, store: store, editsPrompt: editsPrompt, openWindow: openWindow)
    }
}

/// Takes the instructions of Continue Project and Custom Prompt, or with `editsPrompt` shows the exact prompt for
/// editing; the run then starts in the background and reports in the review's banner.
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
        .frame(width: request.editsPrompt ? 760 : 480)
        .navigationTitle("\(action.title) · \(subject?.shortName ?? "")")
        .task(id: request) { await prepare() }
        .waitTelemetry(
            .quickAction, subject: gathersFromGitHub ? subject?.reviewTarget.storageKey : nil, ready: plan != nil,
            failed: loadError != nil)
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
        if request.editsPrompt { promptEditor }
    }

    @ViewBuilder private var promptEditor: some View {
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
    }

    private var buttons: some View {
        HStack {
            Spacer()
            Button("Cancel", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Start Claude") { start() }
                .keyboardShortcut(.defaultAction)
                .commandReturn { start() }
                .disabled(!canStart)
        }
    }

    private var canStart: Bool {
        guard let subject, !quickActions.isBusy(subject.reviewTarget) else { return false }
        if action.takesInstructions && instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
        guard request.editsPrompt else { return true }
        guard let plan, plan.problem == nil else { return false }
        return !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var loadingMessage: String {
        switch action {
        case .fixCI: "Fetching the failing checks and their logs…"
        case .addressReviews: "Fetching the review threads…"
        case .updateBase, .rebase, .deploy, .continueProject, .custom, .smartPublish, .smartDeploy, .newThread: "Finding the checkout…"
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

    /// Fix CI and Address Review Comments read the checks or threads from GitHub before the prompt shows.
    private var gathersFromGitHub: Bool {
        request.editsPrompt && (action == .fixCI || action == .addressReviews)
    }

    private func prepare() async {
        guard request.editsPrompt, let subject else { return }
        do {
            let plan = try await GitHubWork.$surface.withValue(.quickAction) { try await quickActions.prepare(action, on: subject) }
            self.plan = plan
            prompt = plan.prompt.text(instructions: instructions)
        } catch {
            loadError = error.userMessage
        }
    }

    /// Follows the instructions until the user edits the prompt itself.
    private func regeneratePrompt(from old: String, to new: String) {
        guard let plan, prompt == plan.prompt.text(instructions: old) else { return }
        prompt = plan.prompt.text(instructions: new)
    }

    /// The run continues in the background; its progress and errors show in the review's banner.
    private func start() {
        if let plan {
            quickActions.launch(plan, prompt: prompt)
        } else if let subject {
            quickActions.launch(action, on: subject, instructions: instructions)
        }
        dismiss()
    }
}

/// A strip above a review between a quick action's click and its session starting, or with the reason it didn't.
struct QuickActionLaunchBanner: View {
    @Environment(QuickActionRunner.self) private var quickActions
    let target: ReviewTarget
    let launch: QuickActionLaunch

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if launch.error == nil {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
            }
            .bannerIcon()
            VStack(alignment: .leading, spacing: 1) {
                Text(launch.error == nil ? "Starting \(launch.action.title)…" : "\(launch.action.title) didn't start")
                    .font(.callout.weight(.semibold))
                if let error = launch.error {
                    Text(error).font(.caption).foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled)
                }
            }
            Spacer(minLength: 8)
            if launch.error != nil {
                Button("Dismiss", systemImage: "xmark") { quickActions.dismissLaunch(on: target) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .controlSize(.small)
            }
        }
        .bannerStrip(launch.error == nil ? Color.accentColor : .red)
    }
}

/// A strip above a review while a quick action runs on it, and after it finishes until dismissed.
struct QuickActionBanner: View {
    @Environment(QuickActionRunner.self) private var quickActions
    let run: QuickActionRun
    /// Nil without a thread panel; the session then opens in its own app.
    let showThread: (() -> Void)?
    let showLog: () -> Void
    @State private var openError: String?

    var body: some View {
        HStack(spacing: 10) {
            icon.bannerIcon()
            VStack(alignment: .leading, spacing: 1) {
                Text(run.statusTitle).font(.callout.weight(.semibold))
                Text(openError ?? quickActions.problems[run.jobId] ?? detail).font(.caption).foregroundStyle(.secondary).lineLimit(3)
            }
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                // The desktop app can't open a session while its background job runs; T3 opens a thread any time.
                if run.owner == .t3, let showThread {
                    Button("Show Thread", action: showThread)
                        .help("Show the T3 thread beside the review")
                } else if run.owner == .t3 || (run.sessionId != nil && !run.isActive) {
                    Button(run.owner.openTitle) { Task { await showInAgentApp() } }
                        .help(run.owner.openHelp)
                }
                if run.sessionId != nil {
                    Button("Show Log", action: showLog)
                        .help("What Claude has been doing in the session")
                }
                if !run.isActive || quickActions.problems[run.jobId] != nil {
                    Button("Dismiss", systemImage: "xmark") { quickActions.dismiss(run) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                }
            }
            .controlSize(.small)
        }
        .bannerStrip(tint)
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
        let detail = run.phase == .blocked ? "\(started). \(run.owner.answerHint(jobId: run.jobId))" : started
        guard run.owner == .t3, !T3ConnectionModel.shared.isConnected else { return detail }
        return "\(detail) \(T3ConnectionModel.autoModeHint)"
    }

    private var tint: Color {
        switch run.phase {
        case .working: .accentColor
        case .blocked: .orange
        case .finished: .statusGreen
        case .ended: .secondary
        }
    }

    private func showInAgentApp() async {
        do {
            try await SessionOpener.open(sessionId: run.sessionId, threadId: run.owner == .t3 ? run.jobId : nil)
            openError = nil
        } catch {
            openError = error.userMessage
        }
    }
}
