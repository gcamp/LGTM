import SwiftUI

extension TrialPriority {
    var color: Color {
        switch self {
        case .critical: .red
        case .high: .orange
        case .medium: .blue
        case .low: .secondary
        }
    }
}

/// A trial's priority on its row.
struct PriorityLabel: View {
    let priority: TrialPriority

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "flag.fill").imageScale(.small)
            Text(priority.title).fontWeight(.medium)
        }
        .fixedSize()
        .foregroundStyle(.status(priority.color))
        .help("\(priority.title) priority")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(priority.title) priority")
    }
}

/// "Priority ▸" for trials; the one they all have is checked.
struct PriorityMenu: View {
    @Environment(ProjectStore.self) private var projects
    let trials: [LocalTrial]

    var body: some View {
        Menu("Priority", systemImage: "flag") {
            ForEach(TrialPriority.allCases, id: \.self) { priority in
                Toggle(priority.title, isOn: binding(for: priority))
            }
            Divider()
            Toggle("None", isOn: binding(for: nil))
        }
        .disabled(trials.isEmpty)
    }

    private func binding(for priority: TrialPriority?) -> Binding<Bool> {
        Binding(get: { !trials.isEmpty && trials.allSatisfy { $0.priority == priority } }, set: { _ in
            projects.setPriority(priority, for: trials.map(\.id))
        })
    }
}
