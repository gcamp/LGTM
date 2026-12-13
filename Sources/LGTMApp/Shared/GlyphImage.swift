import AppKit
import SwiftUI

/// An SF Symbol by name, or an Octicon by `Octicon.symbol`, sized like a symbol in the current font.
struct GlyphImage: View {
    let symbol: String

    init(_ symbol: String) {
        self.symbol = symbol
    }

    var body: some View {
        if let octicon = Octicon(symbol: symbol) {
            Image(systemName: "circle").hidden().overlay { OcticonShape(octicon: octicon) }
        } else {
            Image(systemName: symbol)
        }
    }
}

/// An Octicon filled in the foreground style, its 16-point grid scaled to fit and centred.
struct OcticonShape: Shape {
    let octicon: Octicon

    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / 16
        let transform = CGAffineTransform(translationX: rect.midX - 8 * scale, y: rect.midY - 8 * scale).scaledBy(x: scale, y: scale)
        return Self.paths[octicon, default: Path()].applying(transform)
    }

    /// Each icon read once.
    private static let paths = Dictionary(uniqueKeysWithValues: Octicon.allCases.map { ($0, SVGPath($0.pathData).path) })
}

extension Octicon {
    /// A template image for places that take only an image, like the menu bar.
    func templateImage(size: CGFloat = 16) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            NSColor.black.setFill()
            NSBezierPath(cgPath: OcticonShape(octicon: self).path(in: rect).cgPath).fill()
            return true
        }
        image.isTemplate = true
        return image
    }
}
