import SwiftUI

extension AppStore {
    /// Reviews with an active snooze, or in a snoozed project, for the sidebar statuses.
    var snoozedTargets: Set<ReviewTarget> {
        let own = Set(snoozes.filter(\.value.isActive).keys.compactMap(ReviewTarget.init(snoozeKey:)))
        let projects = snoozedProjects
        guard !projects.isEmpty else { return own }
        return own.union(sidebar.groups.filter { projects.contains($0.id) }.flatMap(\.items).map(\.target))
    }

    /// The review header's snooze line, whose link opens the snooze sheet. Each blocking PR links to it; the note shows
    /// on hover.
    func snoozeHeaderItem(for target: ReviewTarget) -> DiffHeader.Item {
        guard let record = snooze(for: target) else { return .init(text: "", linkTitle: "Snooze…", linkAction: "snooze") }
        let parts = SnoozeFormat.headerParts(record, now: .now)
        let hover = ["Snoozed \(record.snoozedAt.formatted(.relative(presentation: .named)))", record.note].compactMap(\.self)
        return .init(
            text: parts.map(\.text).joined(), parts: parts, hover: hover.joined(separator: "\n"), linkTitle: "Change",
            linkAction: "snooze")
    }

    /// The repo a bare `repo#n` or `#n` blocker resolves against: the PR's own, or a trial's mirrored draft.
    func blockerDefaultRepo(for subject: SnoozeSubject?) -> String? {
        switch subject {
        case .review(.pullRequest(let ref))?: ref.repo
        case .review(.trial(let id))?: trial(id)?.draftPRRepo
        case .project?, nil: nil
        }
    }
}

/// Presets, a date or a blocking PR, plus an optional note. Shown in the row's popover and the window's sheet.
struct SnoozePicker: View {
    @Environment(AppStore.self) private var store
    let subjects: [SnoozeSubject]
    let done: () -> Void
    @State private var mode: SnoozePickerMode
    @State private var note: String
    @State private var date: Date
    @State private var blockerText = ""
    @State private var showsBlockerError = false
    @FocusState private var focusesBlocker: Bool

    init(subjects: [SnoozeSubject], mode: SnoozePickerMode = .presets, note: String = "", done: @escaping () -> Void) {
        self.subjects = subjects
        self.done = done
        _mode = State(initialValue: mode)
        _note = State(initialValue: note)
        _date = State(initialValue: SnoozePreset.tomorrow.date(from: .now))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Label(title, systemImage: "moon.zzz")
                    .font(.headline)
                Spacer()
                if subjects.contains(where: { store.snooze(for: $0) != nil }) {
                    Button("Unsnooze") {
                        store.unsnooze(subjects)
                        done()
                    }
                    .controlSize(.small)
                }
            }
            if let current {
                Text("Snoozed \(SnoozeFormat.wakeLabel(current, now: .now))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            TextField("Note, e.g. waiting on a deploy", text: $note)
                .textFieldStyle(.roundedBorder)
            switch mode {
            case .presets: presets
            case .date: datePicker
            case .blocker: blockerField
            }
        }
        .padding(14)
        .frame(width: 300)
    }

    private var title: String {
        if subjects.count > 1 { return "Snooze \(subjects.count) Items" }
        if case .project? = subjects.first { return "Snooze Project" }
        return "Snooze"
    }

    private var current: SnoozeRecord? {
        subjects.count == 1 ? subjects.first.flatMap { store.snooze(for: $0) } : nil
    }

    private var presets: some View {
        VStack(alignment: .leading, spacing: 2) {
            let now = Date.now
            ForEach(SnoozePreset.allCases) { preset in
                let wake = preset.date(from: now)
                SnoozeOptionRow(title: preset.title(from: now), detail: SnoozeFormat.detail(wake, now: now)) { snooze(.until(wake)) }
            }
            Divider().padding(.vertical, 3)
            SnoozeOptionRow(title: "Pick a Date…", systemImage: "calendar") { mode = .date }
            SnoozeOptionRow(title: "Until PRs Merge…", systemImage: "arrow.triangle.merge") { mode = .blocker }
        }
    }

    private var datePicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            DatePicker("Date", selection: $date, in: Date.now..., displayedComponents: .date)
                .datePickerStyle(.graphical)
                .labelsHidden()
            DatePicker("Time", selection: $date, displayedComponents: .hourAndMinute)
            footer(confirm: "Snooze", disabled: date <= .now) { snooze(.until(date)) }
        }
    }

    private var blockerField: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("owner/repo#123, repo#124 or PR links", text: $blockerText)
                .textFieldStyle(.roundedBorder)
                .focused($focusesBlocker)
                .onAppear { focusesBlocker = true }
                .onSubmit(snoozeUntilMerged)
                .onChange(of: blockerText) { showsBlockerError = false }
            Text(showsBlockerError ? "Not a list of PR references." : "Wakes once all of them are merged or closed.")
                .font(.caption)
                .foregroundStyle(showsBlockerError ? .red : .secondary)
            footer(confirm: "Snooze", disabled: blockerText.trimmingCharacters(in: .whitespaces).isEmpty, action: snoozeUntilMerged)
        }
    }

    private func footer(confirm: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Button("Back") { mode = .presets }
            Spacer()
            Button(confirm, action: action)
                .keyboardShortcut(.defaultAction)
                .disabled(disabled)
        }
        .padding(.top, 4)
    }

    private func snoozeUntilMerged() {
        let parsed = PullRequestRef.parseList(blockerText, defaultRepo: store.blockerDefaultRepo(for: subjects.first))
        guard let blockers = parsed, !blockers.contains(where: { subjects.contains(.review(.pullRequest($0))) }) else {
            showsBlockerError = true
            return
        }
        snooze(.merged(blockers))
    }

    private func snooze(_ wake: SnoozeWake) {
        store.snooze(subjects, wake: wake, note: note)
        done()
    }
}

/// A full-width choice in the picker, highlighted on hover like a menu item.
private struct SnoozeOptionRow: View {
    let title: String
    var detail: String?
    var systemImage: String?
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let systemImage {
                    Image(systemName: systemImage).frame(width: 16).foregroundStyle(.secondary)
                }
                Text(title)
                Spacer(minLength: 8)
                if let detail { Text(detail).foregroundStyle(.secondary).monospacedDigit() }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .contentShape(.rect)
            .background(Color.primary.opacity(isHovered ? 0.08 : 0), in: .rect(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

/// The window's snooze sheet, for the menus and the review header.
struct SnoozeSheet: View {
    @Environment(AppStore.self) private var store
    let prompt: SnoozePrompt

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            SnoozePicker(subjects: prompt.subjects, mode: prompt.mode, note: existingNote) { store.snoozePrompt = nil }
            Button("Cancel") { store.snoozePrompt = nil }
                .keyboardShortcut(.cancelAction)
                .padding([.horizontal, .bottom], 14)
        }
    }

    private var existingNote: String {
        prompt.subjects.count == 1 ? prompt.subjects.first.flatMap { store.snooze(for: $0) }?.note ?? "" : ""
    }
}

/// The context menu's "Snooze ▸" and, when any is snoozed, "Unsnooze".
struct SnoozeMenu: View {
    @Environment(AppStore.self) private var store
    let subjects: [SnoozeSubject]

    init(subjects: [SnoozeSubject]) {
        self.subjects = subjects
    }

    init(targets: [ReviewTarget]) {
        self.init(subjects: targets.map(SnoozeSubject.review))
    }

    var body: some View {
        Menu("Snooze", systemImage: "moon.zzz") {
            let now = Date.now
            ForEach(SnoozePreset.allCases) { preset in
                let wake = preset.date(from: now)
                Button("\(preset.title(from: now)) (\(SnoozeFormat.detail(wake, now: now)))") {
                    store.snooze(subjects, wake: .until(wake), note: nil)
                }
            }
            Divider()
            Button("Pick a Date…") { store.snoozePrompt = SnoozePrompt(subjects: subjects, mode: .date) }
            Button("Until PRs Merge…") { store.snoozePrompt = SnoozePrompt(subjects: subjects, mode: .blocker) }
            Button("With a Note…") { store.snoozePrompt = SnoozePrompt(subjects: subjects) }
        }
        if subjects.contains(where: { store.snooze(for: $0) != nil }) {
            Button("Unsnooze", systemImage: "sun.max") { store.unsnooze(subjects) }
        }
    }
}

/// The row's hover button: opens the picker, or unsnoozes a snoozed row.
struct SnoozeHoverButton: View {
    @Environment(AppStore.self) private var store
    let target: ReviewTarget
    let isHovered: Bool
    @State private var showsPicker = false

    var body: some View {
        let snoozed = store.snooze(for: target) != nil
        Button(snoozed ? "Unsnooze" : "Snooze…", systemImage: snoozed ? "sun.max" : "moon.zzz") {
            if snoozed { store.unsnooze([.review(target)]) } else { showsPicker = true }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .help(snoozed ? "Unsnooze (⇧⌥⌘S)" : "Snooze… (⌥⌘S)")
        .revealed(isHovered || showsPicker)
        .popover(isPresented: $showsPicker, arrowEdge: .trailing) {
            SnoozePicker(subjects: [.review(target)]) { showsPicker = false }
        }
    }
}

/// A snoozed row's status: when it wakes, and a dot for activity since; the note on hover.
struct SnoozeStatusLabel: View {
    let record: SnoozeRecord
    let hasActivity: Bool
    let detail: String?

    var body: some View {
        HStack(spacing: 5) {
            Text(SnoozeFormat.wakeLabel(record, now: .now))
            if hasActivity {
                Circle().fill(.orange).frame(width: 7, height: 7)
                    .help("New activity since you snoozed it")
            }
        }
        .foregroundStyle(.secondary)
        .help(help)
    }

    private var help: String {
        let parts = [
            "Snoozed \(record.snoozedAt.formatted(.relative(presentation: .named)))", detail, record.note,
        ]
        return parts.compactMap(\.self).joined(separator: "\n")
    }
}

/// Marks a row that just woke up, until it is selected.
struct BackFromSnoozeLabel: View {
    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(.status(.accentColor)).frame(width: 6, height: 6)
            Text("Back from snooze")
        }
        .foregroundStyle(.status(.accentColor))
    }
}
