import SwiftUI

/// Which app runs new agent work, and whether T3 Code can when it is picked.
struct AgentAppSettingsSection: View {
    @AppStorage(Preferences.agentAppKey) private var agentApp = AgentApp.claude
    @State private var report: T3HealthReport?
    @State private var isChecking = false

    init(report: T3HealthReport? = nil) {
        _report = State(initialValue: report)
    }

    var body: some View {
        Section("Agent Work") {
            Picker("Run new agent work in", selection: $agentApp) {
                ForEach(AgentApp.allCases, id: \.self) { app in
                    Text(app.displayName).tag(app)
                }
            }
            Text("Quick actions, and reviews with no session to go to, start there. A session stays with the app running it.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if agentApp == .t3 { t3Rows }
        }
        .task(id: agentApp) {
            if agentApp == .t3 && report == nil { await check() }
        }
    }

    @ViewBuilder private var t3Rows: some View {
        if let report {
            HealthRow(
                title: "t3", healthy: report.version != nil,
                detail: report.version.map { "Version \($0)" } ?? "Not found: \(report.versionError ?? "no output")")
            HealthRow(
                title: "T3 Code server", healthy: report.server != nil,
                detail: report.server.map { "Running at \($0.absoluteString)" } ?? "Not running. Start T3 Code to run agent work.")
                .help("Reads \(T3Home.serverRuntime.path)")
        } else {
            Text("Not checked yet").foregroundStyle(.secondary)
        }
        HStack {
            Spacer()
            if isChecking { ProgressView().controlSize(.small) }
            Button("Check Again") { Task { await check() } }
                .disabled(isChecking)
        }
    }

    private func check() async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        report = await T3HealthCheck.run()
    }
}
