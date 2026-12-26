import SwiftUI

/// What the inspector shows for a review: its files or details, or the T3 thread working on it.
enum InspectorTab: String, CaseIterable, Identifiable {
    case details, thread

    var id: String { rawValue }

    func title(in pane: ReviewPane) -> String {
        switch self {
        case .details: pane == .conversation ? "Details" : "Files"
        case .thread: "Thread"
        }
    }
}

struct InspectorTabs: View {
    let pane: ReviewPane
    @Binding var tab: InspectorTab

    var body: some View {
        Picker("Inspector", selection: $tab) {
            ForEach(InspectorTab.allCases) { Text($0.title(in: pane)).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }
}

/// The T3 thread the review's next message goes to, live, in T3's own page.
struct ThreadInspector: View {
    let model: ReviewModel
    let page: T3ThreadPage
    let sendReview: () -> Void
    /// Nil until the review and T3's database have been read.
    @State private var found: Found?

    private struct Found: Equatable {
        var target: ReviewTarget
        var threadId: String?
    }

    /// Whatever can change which thread is the review's.
    private struct Source: Hashable {
        var target: ReviewTarget
        var isLoaded: Bool
        var sentAt: Date?
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task(id: Source(target: model.target, isLoaded: model.context != nil, sentAt: model.draft.delivery?.at)) {
                let threadId = model.deliveryThreadId
                guard threadId != nil || model.context != nil else { return found = nil }
                found = Found(target: model.target, threadId: threadId)
                if let threadId { await page.show(threadId) }
            }
    }

    @ViewBuilder private var content: some View {
        if let found, found.target == model.target {
            if let threadId = found.threadId { thread(threadId) } else { noThread }
        } else if let problem = model.errorMessage {
            ContentUnavailableView("Couldn't Load the Review", systemImage: "exclamationmark.triangle", description: Text(problem))
        } else {
            ProgressView().controlSize(.small)
        }
    }

    @ViewBuilder private func thread(_ threadId: String) -> some View {
        switch page.phase {
        case .checking:
            ProgressView().controlSize(.small)
        case .signedOut:
            ContentUnavailableView {
                Label("Show T3 Threads Here", systemImage: "text.bubble")
            } description: {
                Text("LGTM signs in to T3 Code on this Mac to read threads, send messages and answer Claude's prompts.")
            } actions: {
                Button("Sign In to T3") { Task { await page.signIn() } }
                openInT3(threadId)
            }
        case .signingIn:
            ProgressView("Signing in to T3…").controlSize(.small)
        case .failed(let reason):
            ContentUnavailableView {
                Label("Couldn't Show the Thread", systemImage: "exclamationmark.triangle")
            } description: {
                Text(reason)
            } actions: {
                Button("Try Again") { Task { await page.retry() } }
                openInT3(threadId)
            }
        case .shown:
            T3ThreadWebView(page: page)
                .overlay { if page.isLoading { ProgressView().controlSize(.small) } }
        }
    }

    private var noThread: some View {
        ContentUnavailableView {
            Label("No T3 Thread", systemImage: "text.bubble")
        } description: {
            Text("Send Claude a review or a question, and the thread working on it shows here.")
        } actions: {
            Button("Message Claude…", action: sendReview)
        }
    }

    private func openInT3(_ threadId: String) -> some View {
        Button("Open in T3") {
            Task {
                do { try await T3Threads.open(threadId) } catch { model.errorMessage = error.userMessage }
            }
        }
    }
}
