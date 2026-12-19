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
    static let snoozed = Glyph(symbol: "moon.zzz", color: .indigo)
    static let myTurn = Glyph(symbol: "hand.raised.fill", color: .purple)

    init(item: ProjectItem) {
        switch item {
        case .trial: self = .trial
        case .pullRequest(let pr): self = pr.myTurn ? .myTurn : Glyph(section: pr.section)
        }
    }
}

extension Glyph {
    /// The filter's symbol for a status, matching the row that shows it.
    init(status: SidebarStatus) {
        switch status {
        case .unread: self.init(symbol: "bell.fill", color: .accentColor)
        case .notReviewed: self.init(symbol: "circle.dashed", color: .secondary)
        case .waitingOnClaude: self.init(symbol: "hourglass", color: .blue)
        case .claudeReplied: self.init(symbol: "text.bubble", color: .purple)
        case .newCommits: self.init(symbol: "arrow.triangle.branch", color: .green)
        case .quickActionRunning: self.init(symbol: "gearshape.2", color: .blue)
        case .draft: self.init(section: .draft)
        case .ciFailing: self.init(section: .ciFailing)
        case .changesRequested: self.init(section: .changesRequested)
        case .handled: self.init(symbol: "checkmark.circle", color: .secondary)
        case .awaitingReview: self.init(section: .awaitingReview)
        case .myTurn: self = .myTurn
        case .readyToMerge: self.init(section: .readyToMerge)
        case .snoozed: self = .snoozed
        }
    }
}

/// A status colour that turns white on a selected row, where green or blue would clash with the accent highlight.
struct StatusStyle: ShapeStyle {
    let color: Color

    func resolve(in environment: EnvironmentValues) -> Color {
        environment.backgroundProminence == .increased ? .white : color
    }
}

extension ShapeStyle where Self == StatusStyle {
    static func status(_ color: Color) -> StatusStyle { StatusStyle(color: color) }
}
