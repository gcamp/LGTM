import SwiftUI

/// A row's leading status symbol.
struct Glyph {
    var symbol: String
    var color: Color

    init(symbol: String, color: Color) {
        self.symbol = symbol
        self.color = color
    }

    init(section: PRSection) {
        switch section {
        case .draft: self.init(symbol: "pencil.circle", color: .secondary)
        case .ciFailing: self.init(symbol: "xmark.circle.fill", color: .red)
        case .changesRequested: self.init(symbol: "exclamationmark.bubble.fill", color: .orange)
        case .readyToMerge: self.init(symbol: "checkmark.circle.fill", color: .green)
        case .awaitingReview: self.init(symbol: "clock", color: .secondary)
        }
    }

    static let trial = Glyph(symbol: "laptopcomputer", color: .accentColor)

    init(item: ProjectItem) {
        switch item {
        case .trial: self = .trial
        case .pullRequest(let pr): self.init(section: pr.section)
        }
    }
}
