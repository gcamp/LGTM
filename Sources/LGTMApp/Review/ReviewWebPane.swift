import SwiftUI

/// A GitHub page opened from a review's link, in place of the review, with the way back to it.
struct ReviewWebPane: View {
    let browser: GitHubBrowser
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            GitHubWebView(browser: browser)
        }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            Button("Back to Review", systemImage: "chevron.left", action: close)
                .help("Return to the review")
            Divider().frame(height: 14)
            // Arrows, since the chevron already means back to the review.
            BrowserNavigation(browser: browser, back: "arrow.left", forward: "arrow.right")
            Text(location)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(browser.currentURL?.absoluteString ?? "")
            Spacer(minLength: 8)
            Button("Open in Browser", systemImage: "safari") {
                if let url = browser.currentURL { NSWorkspace.shared.open(url) }
            }
            .help("Open in Browser (⇧⌘O)")
            .disabled(browser.currentURL == nil)
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    /// "github.com/owner/repo/pull/12/checks", without the scheme or query.
    private var location: String {
        guard let url = browser.currentURL else { return "" }
        return (url.host() ?? "") + url.path()
    }
}
