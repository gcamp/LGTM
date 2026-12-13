import AppKit
import SwiftUI

extension Glyph {
    /// Stand in for SF Symbol names where a GitHub glyph is drawn instead: SF Symbols has neither.
    static let pullRequestSymbol = "lgtm.pull-request"
    static let mergedSymbol = "lgtm.merged"
}

/// An SF Symbol by name, or a drawn GitHub glyph, sized like a symbol in the current font.
struct GlyphImage: View {
    let symbol: String

    init(_ symbol: String) {
        self.symbol = symbol
    }

    var body: some View {
        if let drawn = DrawnGlyph(symbol: symbol) {
            Image(systemName: "circle").hidden().overlay { DrawnGlyphStroke(glyph: drawn) }
        } else {
            Image(systemName: symbol)
        }
    }
}

/// A drawn glyph stroked in proportion to its size, in the foreground style.
private struct DrawnGlyphStroke: View {
    let glyph: DrawnGlyph

    var body: some View {
        GeometryReader { geometry in
            glyph.stroke(style: DrawnGlyph.stroke(for: geometry.size))
        }
    }
}

/// GitHub's pull request and merge glyphs, drawn as commits and branches on a 16-unit grid.
enum DrawnGlyph: Shape {
    /// Two commits on the base, and a branch whose tip arrows back into it.
    case pullRequest
    /// Two commits on the base, and a branch curving into it from a commit on the right.
    case merged

    init?(symbol: String) {
        switch symbol {
        case Glyph.pullRequestSymbol: self = .pullRequest
        case Glyph.mergedSymbol: self = .merged
        default: return nil
        }
    }

    func path(in rect: CGRect) -> Path {
        var grid = Grid(rect)
        switch self {
        case .pullRequest:
            grid.commits([(4, 3), (4, 13), (12, 13)])
            grid.line([(4, 5), (4, 11)])
            grid.path.move(to: grid.point(12, 11))
            grid.path.addLine(to: grid.point(12, 6.5))
            grid.path.addQuadCurve(to: grid.point(9, 3), control: grid.point(12, 3))
            grid.path.addLine(to: grid.point(8.2, 3))
            grid.line([(9.9, 1.3), (8.2, 3), (9.9, 4.7)])
        case .merged:
            grid.commits([(4, 3), (4, 13), (12, 9)])
            grid.line([(4, 5), (4, 11)])
            grid.path.move(to: grid.point(4, 5))
            grid.path.addQuadCurve(to: grid.point(8, 9), control: grid.point(4, 9))
            grid.path.addLine(to: grid.point(10, 9))
        }
        return grid.path
    }

    static func stroke(for size: CGSize) -> StrokeStyle {
        StrokeStyle(lineWidth: max(1.2, min(size.width, size.height) * 0.1), lineCap: .round, lineJoin: .round)
    }

    /// A template image for places that take only an image, like the menu bar.
    func templateImage(size: CGFloat = 16) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            let path = NSBezierPath(cgPath: path(in: rect.insetBy(dx: 0.5, dy: 0.5)).cgPath)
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

    /// The 16-unit grid centred in a rect, and the path drawn on it.
    private struct Grid {
        let unit: CGFloat
        let origin: CGPoint
        var path = Path()

        init(_ rect: CGRect) {
            unit = min(rect.width, rect.height) / 16
            origin = CGPoint(x: rect.midX - 8 * unit, y: rect.midY - 8 * unit)
        }

        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: origin.x + x * unit, y: origin.y + y * unit)
        }

        mutating func commits(_ centers: [(CGFloat, CGFloat)]) {
            let radius = 1.8 * unit
            for (x, y) in centers {
                let center = point(x, y)
                path.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius))
            }
        }

        mutating func line(_ points: [(CGFloat, CGFloat)]) {
            guard let first = points.first else { return }
            path.move(to: point(first.0, first.1))
            for (x, y) in points.dropFirst() { path.addLine(to: point(x, y)) }
        }
    }
}
