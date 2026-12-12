import SwiftUI

/// Whether the Claude Code internals review delivery relies on still work, checked read-only.
struct ClaudeCodeSettingsSection: View {
    let health: ClaudeHealthMonitor

    var body: some View {
        Section("Claude Code") {
            if let report = health.report {
                HealthRow(
                    title: "claude", healthy: report.version != nil,
                    detail: report.version.map { "Version \($0)" } ?? "Not found: \(report.versionError ?? "no output")")
                HealthRow(
                    title: "Live delivery", healthy: report.live.isHealthy, detail: report.live.summary,
                    unverified: report.live == .noSessions)
                    .help("Reads ~/.claude/sessions without messaging any session")
                HealthRow(title: "Background sessions", healthy: report.background.isHealthy, detail: report.background.summary)
                    .help("Runs claude agents --json --all")
            } else {
                Text("Not checked yet").foregroundStyle(.secondary)
            }
            HStack {
                if let checkedAt = health.report?.checkedAt {
                    Text("Checked \(checkedAt.formatted(date: .omitted, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if health.isChecking { ProgressView().controlSize(.small) }
                Button("Check Again") { Task { await health.check() } }
                    .disabled(health.isChecking)
            }
        }
    }
}

private struct HealthRow: View {
    let title: String
    let healthy: Bool
    let detail: String
    var unverified = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: unverified ? "minus.circle" : healthy ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(unverified ? Color.secondary : healthy ? .green : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
