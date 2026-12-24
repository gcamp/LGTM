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
    /// The state that matters most on the Mac's row: snoozed, then ready, failing, blocked, waiting, then the user's turn.
    var glyph: Glyph {
        let symbol = if case .trial = target { "flask" } else { "arrow.triangle.pull" }
        if isSnoozed { return Glyph(symbol: "moon.zzz", color: .gray) }
        if statuses.contains(.readyToMerge) { return Glyph(symbol: "checkmark", color: .green) }
        if statuses.contains(.ciFailing) { return Glyph(symbol: "xmark", color: .red) }
        if statuses.contains(.changesRequested) { return Glyph(symbol: symbol, color: .orange) }
        if statuses.contains(.claudeReplied) { return Glyph(symbol: "text.bubble", color: .green) }
        if statuses.contains(.draft) || isWaiting { return Glyph(symbol: symbol, color: .gray) }
        return Glyph(symbol: symbol, color: .accentColor)
    }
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
