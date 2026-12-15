import SwiftUI

/// The session's recent conversation, read from its transcript and refreshed while open.
struct SessionLogSheet: View {
    @Environment(\.dismiss) private var dismiss
    let sessionId: String
    @State private var entries: [SessionLog.Entry] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Session \(sessionId.prefix(8))").font(.headline)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if entries.isEmpty {
                            Text("No transcript yet.").foregroundStyle(.secondary)
                        }
                        ForEach(entries) { entry in
                            SessionLogRow(entry: entry).id(entry.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                }
                .onChange(of: entries.last?.id) { _, last in
                    if let last { proxy.scrollTo(last, anchor: .bottom) }
                }
            }
        }
        .padding(20)
        .frame(width: 760, height: 560)
        .task {
            while !Task.isCancelled {
                entries = SessionLog.entries(sessionId: sessionId)
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
}

private struct SessionLogRow: View {
    let entry: SessionLog.Entry

    var body: some View {
        switch entry.role {
        case .tool:
            Text(entry.text).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(4)
        case .user:
            Text(entry.text).font(.callout).padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary, in: .rect(cornerRadius: 6)).lineLimit(12)
        case .assistant:
            Text(AttributedString(inlineMarkdown: entry.text)).font(.callout)
        }
    }
}
