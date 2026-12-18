import SwiftUI

extension View {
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
