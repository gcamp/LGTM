import SwiftUI

/// How urgent a priority is as bars, one for low up to four for critical. Gray, to leave color to the statuses.
struct PriorityBars: View {
    let priority: TrialPriority

    var body: some View {
        // Just under the last lit bar's share, so rounding never lights the next one.
        let lit = Double(TrialPriority.allCases.count - priority.rank) - 0.5
        Image(systemName: "cellularbars", variableValue: lit / Double(TrialPriority.allCases.count))
            .foregroundStyle(.status(.secondary))
    }
}

/// A trial's priority on its row.
struct PriorityLabel: View {
    let priority: TrialPriority

    var body: some View {
        HStack(spacing: 3) {
            PriorityBars(priority: priority)
            Text(priority.title).foregroundStyle(.secondary)
        }
        .fixedSize()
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
