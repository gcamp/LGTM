import SwiftUI

/// The thread's column beside the review, apart from the inspector so each opens, closes and sizes on its own.
struct ThreadColumn: View {
    let model: ReviewModel
    let window: MainWindowState
    /// What the review and this column share.
    let available: CGFloat
    @AppStorage(Preferences.threadWidthKey) private var width = Double(ThreadColumn.idealWidth)
    @State private var dragged: CGFloat?

    static let idealWidth: CGFloat = 460
    /// T3 lays a thread out for a phone below 768 pt, and needs a phone's width.
    static let widths: ClosedRange<CGFloat> = 380...760
    static let reviewMinWidth: CGFloat = 400

    /// The width the user picked, less what the review needs to stay readable.
    static func width(_ wanted: CGFloat, in available: CGFloat) -> CGFloat {
        max(widths.lowerBound, min(wanted, widths.upperBound, available - reviewMinWidth))
    }

    var body: some View {
        ThreadPanel(
            model: model, page: window.threadPage, picked: window.pickedThreadId(of: model.target),
            showOwn: { window.showThread(of: model.target) }, sendReview: { window.sheet = .send })
            .background(background)
            .frame(width: Self.width(dragged ?? width, in: available))
            .overlay(alignment: .leading) { Divider() }
            .overlay(alignment: .leading) { resizeHandle }
    }

    private var background: Color {
        Color(nsColor: (window.threadPage.phase == .shown ? window.threadPage.background : nil) ?? .textBackgroundColor)
    }

    private var resizeHandle: some View {
        Color.clear
            .frame(width: 9)
            .contentShape(.rect)
            .pointerStyle(.columnResize)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { drag in
                        dragged = Self.width(Self.width(width, in: available) - drag.translation.width, in: available)
                    }
                    .onEnded { _ in
                        if let dragged { width = dragged }
                        dragged = nil
                    })
            .offset(x: -4)
            .accessibilityHidden(true)
    }
}

/// The T3 thread the review's next message goes to, or the one picked from a banner, live, in T3's own page.
struct ThreadPanel: View {
    let model: ReviewModel
    let page: T3ThreadPage
    let picked: String?
    let showOwn: () -> Void
    let sendReview: () -> Void
    /// Nil until the review and T3's database have been read.
    @State private var found: Found?

    private struct Found: Equatable {
        var target: ReviewTarget
        var threadId: String?
        /// The review has a thread of its own besides the picked one.
        var hasOther = false
    }

    /// Whatever can change which thread is the review's.
    private struct Source: Hashable {
        var target: ReviewTarget
        var isLoaded: Bool
        var sentAt: Date?
        var picked: String?
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task(id: source) {
                let own = model.deliveryThreadId
                let threadId = picked ?? own
                guard threadId != nil || model.context != nil else { return found = nil }
                found = Found(target: model.target, threadId: threadId, hasOther: own != nil && own != threadId)
                if let threadId { await page.show(threadId) }
            }
    }

    private var source: Source {
        Source(target: model.target, isLoaded: model.context != nil, sentAt: model.draft.delivery?.at, picked: picked)
    }

    @ViewBuilder private var content: some View {
        if let found, found.target == model.target {
            if let threadId = found.threadId {
                VStack(spacing: 0) {
                    actions(threadId, hasOther: found.hasOther)
                    thread.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                noThread
            }
        } else if let problem = model.errorMessage {
            ContentUnavailableView("Couldn't Load the Review", systemImage: "exclamationmark.triangle", description: Text(problem))
        } else {
            ProgressView().controlSize(.small)
        }
    }

    private func actions(_ threadId: String, hasOther: Bool) -> some View {
        HStack {
            if hasOther {
                Button("Review's Thread", systemImage: "chevron.backward", action: showOwn)
                    .help("Go back to the thread this review's messages go to")
            }
            Spacer()
            Button("Open in T3", systemImage: "arrow.up.forward.app") { openInT3(threadId) }
                .help("Open this thread in T3 Code")
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.top, 8)
    }

    @ViewBuilder private var thread: some View {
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

    private func openInT3(_ threadId: String) {
        Task {
            do { try await T3Threads.open(threadId) } catch { model.errorMessage = error.userMessage }
        }
    }
}
