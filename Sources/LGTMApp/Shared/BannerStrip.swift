import SwiftUI

extension View {
    func compactBanner() -> some View {
        padding(.horizontal, 12)
            .padding(.vertical, 6)
            .glassEffect(.regular, in: .rect(cornerRadius: 14))
    }

    /// The tinted glass card a banner floats on over the page; `dense` for a one-line bar of buttons.
    func bannerStrip(_ tint: Color, dense: Bool = false) -> some View {
        padding(.horizontal, 12)
            .padding(.vertical, dense ? 6 : 8)
            .glassEffect(.regular.tint(tint.opacity(dense ? 0.14 : 0.2)), in: .rect(cornerRadius: dense ? 14 : 18))
    }

    /// A banner's leading symbol, in a fixed column so titles line up.
    func bannerIcon() -> some View {
        font(.title3).frame(width: 22)
    }
}

/// Register the compact controls directly with AppKit so it handles tooltip timing and placement.
struct BannerHint: ViewModifier {
    let text: String
    var compact = true

    func body(content: Content) -> some View {
        if compact {
            content
                .accessibilityHint(Text(text))
                .overlay { TooltipRegion(text: text) }
        } else {
            content.help(text)
        }
    }
}

private struct TooltipRegion: NSViewRepresentable {
    let text: String

    final class Region: NSView {
        // Let clicks reach the SwiftUI button underneath the tooltip region.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Region { Region() }

    func updateNSView(_ view: Region, context: Context) {
        if view.toolTip != text { view.toolTip = text }
    }
}
