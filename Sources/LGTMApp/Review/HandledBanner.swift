import SwiftUI

/// Above a changes-requested PR: marks the requested changes as dealt with, which takes it out of the badge.
struct HandledBanner: View {
    let pr: RemotePR

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: pr.handled ? "checkmark.circle.fill" : Glyph(section: pr.section).symbol)
                .foregroundStyle(pr.handled ? Color.secondary : Glyph(section: pr.section).color)
                .bannerIcon()
            Text(pr.handled ? "Changes requested, handled" : "Changes requested")
                .font(.callout.weight(.semibold))
            Spacer(minLength: 8)
            HandledButton(pr: pr)
        }
        .controlSize(.small)
        .bannerStrip(pr.handled ? Color.secondary : Glyph(section: pr.section).color, dense: true)
    }
}

/// Marks a changes-requested PR's review as dealt with, or takes the mark back.
struct HandledButton: View {
    @Environment(AppStore.self) private var store
    let pr: RemotePR

    var body: some View {
        if pr.handled {
            Button("Unmark as Handled") { store.setHandled(false, for: pr) }
                .help("Unmark as Handled (⇧⌘H)")
        } else {
            Button("Mark as Handled", systemImage: "checkmark.circle") { store.setHandled(true, for: pr) }
                .buttonStyle(.borderedProminent)
                .help("Mark as Handled (⇧⌘H)")
        }
    }
}
