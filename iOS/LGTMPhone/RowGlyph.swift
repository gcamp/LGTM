import LGTMSync
import SwiftUI

/// What a row is about, at a glance: a symbol and the color of its state.
struct Glyph {
    let symbol: String
    let color: Color
}

extension Glyph {
    /// Match the Mac filter's symbols, including its softer green in dark mode.
    init(status: SidebarStatus, scheme: ColorScheme) {
        let green: Color = scheme == .dark ? Color(red: 0x3f / 255, green: 0xb9 / 255, blue: 0x50 / 255) : .green
        switch status {
        case .unread: self.init(symbol: "bell.fill", color: .accentColor)
        case .notReviewed: self.init(symbol: "circle.dashed", color: .secondary)
        case .waitingOnClaude: self.init(symbol: "hourglass", color: .blue)
        case .claudeReplied: self.init(symbol: "text.bubble", color: green)
        case .newCommits: self.init(symbol: "arrow.triangle.branch", color: green)
        case .quickActionRunning: self.init(symbol: "gearshape.2", color: .blue)
        case .draft: self.init(symbol: "pencil.circle", color: .secondary)
        case .ciFailing: self.init(symbol: "xmark.circle.fill", color: .red)
        case .changesRequested: self.init(symbol: "exclamationmark.bubble.fill", color: .orange)
        case .handled: self.init(symbol: "checkmark.circle", color: .secondary)
        case .awaitingReview: self.init(symbol: "clock", color: .secondary)
        case .myTurn: self.init(symbol: "hand.raised.fill", color: .purple)
        case .readyToMerge: self.init(symbol: "checkmark.circle.fill", color: green)
        case .snoozed: self.init(symbol: "moon.zzz", color: .indigo)
        }
    }
}

/// A row's glyph in a filled rounded square, with the unread dot on its corner.
struct RowGlyph: View {
    let glyph: Glyph
    let unread: Bool

    var body: some View {
        Image(systemName: glyph.symbol)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 34, height: 34)
            .background(glyph.color.gradient, in: .rect(cornerRadius: 9))
            .overlay(alignment: .topTrailing) {
                if unread {
                    Circle()
                        .fill(.tint)
                        .frame(width: 11, height: 11)
                        .background(Circle().fill(Color(.secondarySystemGroupedBackground)).padding(-2))
                        .offset(x: 4, y: -4)
                        .accessibilityLabel("Unread")
                }
            }
    }
}

extension RemoteIndex.Item {
    /// Prefer a status that explains why the row matched. A draft can also have a review
    /// status, and a PR without reviewers can be both My Turn and Awaiting Review.
    func glyph(for filter: SidebarFilter, scheme: ColorScheme) -> Glyph {
        var available = statuses
        if isSnoozed { available.insert(.snoozed) }
        let matching = available.intersection(filter.statuses)
        let candidates = matching.isEmpty ? available : matching
        if let status = Self.displayOrder.first(where: candidates.contains) {
            return Glyph(status: status, scheme: scheme)
        }

        // Older indexes may have no status information.
        let symbol = if case .trial = target { "flask" } else { "arrow.triangle.pull" }
        return Glyph(symbol: symbol, color: .accentColor)
    }

    private static let displayOrder: [SidebarStatus] = [
        .snoozed, .quickActionRunning, .readyToMerge, .ciFailing, .changesRequested, .myTurn,
        .claudeReplied, .newCommits, .waitingOnClaude, .handled, .awaitingReview, .draft, .notReviewed, .unread,
    ]
}

extension RemoteIndex.InboxEntry {
    /// The thread's kind from its GitHub URL, colored by why GitHub notified.
    var glyph: Glyph {
        let path = url?.pathComponents ?? []
        let symbol = if target != nil || path.contains("pull") { "arrow.triangle.pull" }
            else if path.contains("issues") { "smallcircle.filled.circle" }
            else if path.contains("discussions") { "bubble.left.and.bubble.right" }
            else if path.contains("releases") { "tag" }
            else { "bell" }
        let color: Color = switch reason {
        case "Review requested", "Approval requested": .orange
        case "Mentioned", "Team mentioned": .indigo
        case "Assigned": .green
        case "New activity", "Comment": .blue
        case "Security alert": .red
        default: .gray
        }
        return Glyph(symbol: symbol, color: color)
    }
}
