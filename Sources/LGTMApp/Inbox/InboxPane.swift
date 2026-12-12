import SwiftUI

/// An opened inbox thread: a slim toolbar above its GitHub page.
struct InboxPane: View {
    @Environment(InboxPoller.self) private var inbox
    let item: InboxItem
    let browser: GitHubBrowser

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            GitHubWebView(browser: browser)
        }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            BrowserNavigation(browser: browser)
            Image(systemName: item.glyph.symbol)
                .foregroundStyle(item.glyph.color)
                .padding(.leading, 4)
            Text(item.title)
                .fontWeight(.semibold)
                .lineLimit(1)
                .help(item.title)
            Text(item.location)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
            if item.doneOnGitHub {
                Label("Done on GitHub", systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            Spacer(minLength: 8)
            Button("Open in Browser", systemImage: "safari") { inbox.openInBrowser(item, at: browser.currentURL) }
                .help("Open in Browser (⇧⌘O)")
            Button("Mark as Done", systemImage: "checkmark") { inbox.markDone([item]) }
                .help("Mark as Done (⇧⌘D)")
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }
}
