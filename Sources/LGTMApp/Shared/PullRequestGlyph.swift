import AppKit
import SwiftUI

extension Glyph {
    /// Stands in for an SF Symbol name where a pull request is drawn: SF Symbols has no pull request icon.
    static let pullRequestSymbol = "lgtm.pull-request"
}

/// An SF Symbol by name, or the drawn pull request, sized like a symbol in the current font.
struct GlyphImage: View {
    let symbol: String

    init(_ symbol: String) {
        self.symbol = symbol
    }

    var body: some View {
        if symbol == Glyph.pullRequestSymbol {
            Image(systemName: "circle").hidden().overlay { PullRequestStroke() }
        } else {
            Image(systemName: symbol)
        }
    }
}

/// The pull request shape stroked in proportion to its size, in the foreground style.
private struct PullRequestStroke: View {
    var body: some View {
        GeometryReader { geometry in
            PullRequestShape().stroke(style: PullRequestShape.stroke(for: geometry.size))
        }
    }
}

/// Two commits on the base, and a branch whose tip arrows back into it, on a 16-unit grid.
struct PullRequestShape: Shape {
    func path(in rect: CGRect) -> Path {
        let unit = min(rect.width, rect.height) / 16
        let origin = CGPoint(x: rect.midX - 8 * unit, y: rect.midY - 8 * unit)
        let radius = 1.8 * unit
        var path = Path()
        for (x, y) in [(4.0, 3.0), (4, 13), (12, 13)] {
            let center = Self.point(x, y, unit: unit, origin: origin)
            path.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius))
        }
        path.move(to: Self.point(4, 5, unit: unit, origin: origin))
        path.addLine(to: Self.point(4, 11, unit: unit, origin: origin))
        path.move(to: Self.point(12, 11, unit: unit, origin: origin))
        path.addLine(to: Self.point(12, 6.5, unit: unit, origin: origin))
        path.addQuadCurve(to: Self.point(9, 3, unit: unit, origin: origin), control: Self.point(12, 3, unit: unit, origin: origin))
        path.addLine(to: Self.point(8.2, 3, unit: unit, origin: origin))
        path.move(to: Self.point(9.9, 1.3, unit: unit, origin: origin))
        path.addLine(to: Self.point(8.2, 3, unit: unit, origin: origin))
        path.addLine(to: Self.point(9.9, 4.7, unit: unit, origin: origin))
        return path
    }

    static func stroke(for size: CGSize) -> StrokeStyle {
        StrokeStyle(lineWidth: max(1.2, min(size.width, size.height) * 0.1), lineCap: .round, lineJoin: .round)
    }

    /// A template image for places that take only an image, like the menu bar.
    static func templateImage(size: CGFloat = 16) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            let path = NSBezierPath(cgPath: PullRequestShape().path(in: rect.insetBy(dx: 0.5, dy: 0.5)).cgPath)
            path.lineWidth = Self.stroke(for: rect.size).lineWidth
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            NSColor.black.setStroke()
            path.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func point(_ x: CGFloat, _ y: CGFloat, unit: CGFloat, origin: CGPoint) -> CGPoint {
        CGPoint(x: origin.x + x * unit, y: origin.y + y * unit)
    }
}
