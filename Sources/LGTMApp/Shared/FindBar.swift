import SwiftUI
import WebKit

/// ⌘F over whichever page the window shows: the diff, a conversation or a GitHub page.
@MainActor
@Observable
final class PageFinder {
    var isShown = false
    var text = ""
    private(set) var notFound = false
    /// Bumped by Find… so the field takes focus again when the bar is already up.
    private(set) var focusRequest = 0
    var webView: WKWebView?

    var canFind: Bool { webView != nil }

    func show() {
        isShown = true
        focusRequest += 1
    }

    func close() {
        isShown = false
        notFound = false
        // Find leaves its match selected and highlighted.
        webView?.evaluateJavaScript("window.getSelection().removeAllRanges()")
    }

    func find(backwards: Bool = false) {
        guard let webView, !text.isEmpty else {
            notFound = false
            return
        }
        let configuration = WKFindConfiguration()
        configuration.backwards = backwards
        configuration.wraps = true
        configuration.caseSensitive = false
        webView.find(text, configuration: configuration) { [weak self] result in
            self?.notFound = !result.matchFound
        }
    }
}

private struct FindBar: View {
    @Bindable var finder: PageFinder
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find in page", text: $finder.text)
                .textFieldStyle(.plain)
                .focused($focused)
                .onChange(of: finder.text) { finder.find() }
                .onKeyPress(.return, phases: .down) { press in
                    finder.find(backwards: press.modifiers.contains(.shift))
                    return .handled
                }
                .onExitCommand { finder.close() }
            if finder.notFound {
                Text("Not found").foregroundStyle(.red).font(.caption)
            }
            ControlGroup {
                Button("Previous", systemImage: "chevron.left") { finder.find(backwards: true) }
                Button("Next", systemImage: "chevron.right") { finder.find() }
            }
            .labelStyle(.iconOnly)
            .fixedSize()
            .disabled(finder.text.isEmpty)
            Button("Done") { finder.close() }
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .onChange(of: finder.focusRequest, initial: true) { focused = true }
    }
}

extension View {
    /// Makes `webView` the one Find searches while this view shows, with the find bar above it.
    func findable(_ webView: WKWebView, finder: PageFinder) -> some View {
        safeAreaInset(edge: .top, spacing: 0) {
            if finder.isShown { FindBar(finder: finder) }
        }
        .onAppear { finder.webView = webView }
        .onDisappear { if finder.webView === webView { finder.webView = nil } }
    }
}
