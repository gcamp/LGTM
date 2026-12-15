import SwiftUI

/// Which app runs new agent work, and whether T3 Code can when it is picked.
struct AgentAppSettingsSection: View {
    @AppStorage(Preferences.agentAppKey) private var agentApp = AgentApp.claude
    @State private var report: T3HealthReport?
    @State private var isChecking = false
    private let debugConnection: T3ConnectionModel?

    /// `connection` stands in for the shared one in snapshots.
    init(report: T3HealthReport? = nil, connection: T3ConnectionModel? = nil) {
        _report = State(initialValue: report)
        debugConnection = connection
    }

    private var connection: T3ConnectionModel { debugConnection ?? .shared }

    var body: some View {
        Section {
            Picker("Run new agent work in", selection: $agentApp) {
                ForEach(AgentApp.allCases, id: \.self) { app in
                    Text(app.displayName).tag(app)
                }
            }
        } header: {
            Text("Agent Work")
        } footer: {
            SettingsFooter("Quick actions, and reviews with no session to go to, start there. A session stays with the app running it.")
        }
        .task(id: agentApp) {
            if agentApp == .t3 && report == nil { await check() }
        }
        if agentApp == .t3 {
            Section("T3 Code") {
                t3Rows
                connectionRow
            }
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

    /// Auto mode needs LGTM approved as an MCP client on T3's own consent page.
    @ViewBuilder private var connectionRow: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(connectionTitle)
                Text(connectionDetail)
                    .font(.caption)
                    .foregroundStyle(connection.problem == nil ? Color.secondary : .orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            Spacer()
            if connection.isWaitingForApproval {
                ProgressView().controlSize(.small)
                Button("Cancel") { connection.cancel() }
            } else if connection.isConnected {
                Button("Disconnect") { Task { await connection.disconnect() } }
            } else {
                Button("Connect to T3") { Task { await connection.connect() } }
                    .disabled(report?.server == nil)
            }
        }
    }

    private var connectionTitle: String {
        if connection.isWaitingForApproval { return "Waiting for approval in T3 Code…" }
        guard connection.isConnected, let expiresAt = connection.expiresAt else { return "Not connected" }
        return "Connected (expires \(expiresAt.formatted(date: .abbreviated, time: .shortened)))"
    }

    private var connectionDetail: String {
        if connection.isWaitingForApproval { return "Pick Auto on T3's page, then Approve." }
        if let problem = connection.problem { return problem }
        return connection.isConnected
            ? "Threads start in auto mode."
            : "Without a connection threads start supervised and stop at every permission prompt."
    }

    private func check() async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        report = await T3HealthCheck.run()
    }
}
