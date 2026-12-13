import CoreGraphics
import Testing
@testable import LGTMApp

struct SVGPathTests {
    @Test func readsLinesAndClosesSubpaths() {
        let rect = SVGPath("M2 2h10v10H2z").path.boundingRect
        #expect(rect == CGRect(x: 2, y: 2, width: 10, height: 10))
    }

    @Test func drawsArcsAsCurvesWithinTheirCircle() {
        let rect = SVGPath("M0 8a8 8 0 1 0 16 0a8 8 0 1 0-16 0Z").path.boundingRect
        #expect(abs(rect.minX) < 0.01 && abs(rect.minY) < 0.01 && abs(rect.maxX - 16) < 0.01 && abs(rect.maxY - 16) < 0.01)
    }

    @Test func readsArcFlagsThatTouchTheNextNumber() {
        let rect = SVGPath("M0 0a1 1 0 011 1").path.currentPoint
        #expect(rect == CGPoint(x: 1, y: 1))
    }

    @Test func readsNumbersSeparatedOnlyBySignsAndDots() {
        let point = SVGPath("M1-2l.5.5").path.currentPoint
        #expect(point == CGPoint(x: 1.5, y: -1.5))
    }
}
