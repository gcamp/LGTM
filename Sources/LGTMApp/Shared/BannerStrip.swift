import SwiftUI

extension View {
    /// The tinted strip a banner draws under the toolbar; `dense` for a one-line bar of buttons.
    func bannerStrip(_ tint: Color, dense: Bool = false) -> some View {
        padding(.horizontal, 12)
            .padding(.vertical, dense ? 6 : 8)
            .background(tint.opacity(dense ? 0.12 : 0.14))
            .overlay(alignment: .bottom) { Divider() }
            .background(.bar)
    }

    /// A banner's leading symbol, in a fixed column so titles line up.
    func bannerIcon() -> some View {
        font(.title3).frame(width: 22)
    }
}
