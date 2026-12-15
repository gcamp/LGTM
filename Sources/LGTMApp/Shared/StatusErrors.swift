import SwiftUI

/// The last PR poll's failure and the last project edit that couldn't be saved, above a divider; nothing without them.
struct StatusErrors: View {
    @Environment(PRPoller.self) private var poller
    @Environment(ProjectStore.self) private var projects

    var body: some View {
        if poller.lastError != nil || projects.lastError != nil {
            VStack(spacing: 0) {
                messages
                Divider()
            }
        }
    }

    private var messages: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let error = poller.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
            }
            if let error = projects.lastError {
                HStack(alignment: .firstTextBaseline) {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                    Spacer(minLength: 0)
                    Button("Dismiss", systemImage: "xmark") { projects.lastError = nil }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .font(.callout)
        .foregroundStyle(.orange)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
    }
}
