import SwiftUI

/// Reads an SVG path's `d` attribute into a SwiftUI path, in the SVG's own coordinates.
struct SVGPath {
    private(set) var path = Path()
    private var scanner: Scanner
    private var current = CGPoint.zero
    private var start = CGPoint.zero
    private var lastControl: CGPoint?
    private var lastCommand: Character = " "

    init(_ data: String) {
        scanner = Scanner(data)
        while let command = scanner.command() {
            draw(command)
        }
    }

    /// Walks the path data: commands, numbers, and arc flags, which are single digits that may touch the next number.
    private struct Scanner {
        private let characters: [Character]
        private var index = 0

        init(_ data: String) {
            characters = Array(data)
        }

        var hasNumber: Bool {
            mutating get {
                skipSeparators()
                guard index < characters.count else { return false }
                let character = characters[index]
                return character.isNumber || character == "-" || character == "+" || character == "."
            }
        }

        mutating func command() -> Character? {
            skipSeparators()
            guard index < characters.count, characters[index].isLetter else { return nil }
            defer { index += 1 }
            return characters[index]
        }

        mutating func number() -> CGFloat {
            skipSeparators()
            var text = ""
            if index < characters.count, characters[index] == "-" || characters[index] == "+" {
                text.append(characters[index])
                index += 1
            }
            var seenDot = false, seenExponent = false
            while index < characters.count {
                let character = characters[index]
                if character.isNumber {
                    text.append(character)
                } else if character == ".", !seenDot, !seenExponent {
                    seenDot = true
                    text.append(character)
                } else if character == "e" || character == "E", !seenExponent {
                    seenExponent = true
                    text.append(character)
                    if index + 1 < characters.count, characters[index + 1] == "-" || characters[index + 1] == "+" {
                        index += 1
                        text.append(characters[index])
                    }
                } else {
                    break
                }
                index += 1
            }
            return CGFloat(Double(text) ?? 0)
        }

        mutating func flag() -> Bool {
            skipSeparators()
            guard index < characters.count else { return false }
            defer { index += 1 }
            return characters[index] == "1"
        }

        private mutating func skipSeparators() {
            while index < characters.count, characters[index] == " " || characters[index] == "," || characters[index].isNewline {
                index += 1
            }
        }
    }

    private var hasNumber: Bool {
        mutating get { scanner.hasNumber }
    }

    private mutating func number() -> CGFloat {
        scanner.number()
    }

    private mutating func flag() -> Bool {
        scanner.flag()
    }

    private mutating func point(relative: Bool) -> CGPoint {
        let x = number(), y = number()
        return relative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
    }

    private mutating func draw(_ command: Character) {
        let relative = command.isLowercase
        repeat {
            switch command.uppercased().first! {
            case "M":
                current = point(relative: relative)
                start = current
                path.move(to: current)
                lastCommand = command
                // Further pairs after a move are lines.
                while hasNumber {
                    current = point(relative: relative)
                    path.addLine(to: current)
                }
                lastControl = nil
                return
            case "L":
                current = point(relative: relative)
                path.addLine(to: current)
                lastControl = nil
            case "H":
                let x = number()
                current.x = relative ? current.x + x : x
                path.addLine(to: current)
                lastControl = nil
            case "V":
                let y = number()
                current.y = relative ? current.y + y : y
                path.addLine(to: current)
                lastControl = nil
            case "C":
                let first = point(relative: relative), second = point(relative: relative), end = point(relative: relative)
                path.addCurve(to: end, control1: first, control2: second)
                lastControl = second
                current = end
            case "S":
                let first = reflected(for: ["C", "S"]), second = point(relative: relative), end = point(relative: relative)
                path.addCurve(to: end, control1: first, control2: second)
                lastControl = second
                current = end
            case "Q":
                let control = point(relative: relative), end = point(relative: relative)
                path.addQuadCurve(to: end, control: control)
                lastControl = control
                current = end
            case "T":
                let control = reflected(for: ["Q", "T"]), end = point(relative: relative)
                path.addQuadCurve(to: end, control: control)
                lastControl = control
                current = end
            case "A":
                let rx = number(), ry = number(), rotation = number()
                let large = flag(), sweep = flag()
                let end = point(relative: relative)
                addArc(to: end, radii: CGSize(width: rx, height: ry), rotation: rotation, large: large, sweep: sweep)
                lastControl = nil
                current = end
            case "Z":
                path.closeSubpath()
                current = start
                lastControl = nil
                lastCommand = command
                return
            default:
                return
            }
            lastCommand = command
        } while hasNumber
    }

    private func reflected(for commands: Set<Character>) -> CGPoint {
        guard let lastControl, commands.contains(lastCommand.uppercased().first!) else { return current }
        return CGPoint(x: 2 * current.x - lastControl.x, y: 2 * current.y - lastControl.y)
    }

    /// SVG's endpoint arc, converted to its centre form and drawn as cubic curves.
    private mutating func addArc(to end: CGPoint, radii: CGSize, rotation degrees: CGFloat, large: Bool, sweep: Bool) {
        var rx = abs(radii.width), ry = abs(radii.height)
        guard rx > 0, ry > 0, current != end else { return path.addLine(to: end) }
        let phi = degrees * .pi / 180
        let cosPhi = cos(phi), sinPhi = sin(phi)
        let dx = (current.x - end.x) / 2, dy = (current.y - end.y) / 2
        let x1 = cosPhi * dx + sinPhi * dy, y1 = -sinPhi * dx + cosPhi * dy
        let lambda = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry)
        if lambda > 1 { rx *= lambda.squareRoot(); ry *= lambda.squareRoot() }
        let numerator = max(0, rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1)
        var factor = (numerator / (rx * rx * y1 * y1 + ry * ry * x1 * x1)).squareRoot()
        if large == sweep { factor = -factor }
        let cx1 = factor * rx * y1 / ry, cy1 = -factor * ry * x1 / rx
        let center = CGPoint(
            x: cosPhi * cx1 - sinPhi * cy1 + (current.x + end.x) / 2,
            y: sinPhi * cx1 + cosPhi * cy1 + (current.y + end.y) / 2)
        let startAngle = atan2((y1 - cy1) / ry, (x1 - cx1) / rx)
        var delta = atan2((-y1 - cy1) / ry, (-x1 - cx1) / rx) - startAngle
        if sweep && delta < 0 { delta += 2 * .pi }
        if !sweep && delta > 0 { delta -= 2 * .pi }
        let segments = Int((abs(delta) / (.pi / 2)).rounded(.up))
        let step = delta / CGFloat(segments)
        let k = 4 / 3 * tan(step / 4)
        var angle = startAngle
        for _ in 0..<segments {
            let next = angle + step
            let p1 = Self.ellipse(angle, center, rx, ry, cosPhi, sinPhi)
            let p2 = Self.ellipse(next, center, rx, ry, cosPhi, sinPhi)
            let d1 = Self.derivative(angle, rx, ry, cosPhi, sinPhi)
            let d2 = Self.derivative(next, rx, ry, cosPhi, sinPhi)
            path.addCurve(
                to: p2, control1: CGPoint(x: p1.x + k * d1.x, y: p1.y + k * d1.y),
                control2: CGPoint(x: p2.x - k * d2.x, y: p2.y - k * d2.y))
            angle = next
        }
    }

    private static func ellipse(
        _ angle: CGFloat, _ center: CGPoint, _ rx: CGFloat, _ ry: CGFloat, _ cosPhi: CGFloat, _ sinPhi: CGFloat
    ) -> CGPoint {
        let x = rx * cos(angle), y = ry * sin(angle)
        return CGPoint(x: center.x + cosPhi * x - sinPhi * y, y: center.y + sinPhi * x + cosPhi * y)
    }

    private static func derivative(_ angle: CGFloat, _ rx: CGFloat, _ ry: CGFloat, _ cosPhi: CGFloat, _ sinPhi: CGFloat) -> CGPoint {
        let x = -rx * sin(angle), y = ry * cos(angle)
        return CGPoint(x: cosPhi * x - sinPhi * y, y: sinPhi * x + cosPhi * y)
    }
}
