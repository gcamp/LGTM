import SwiftUI

/// Above a PR that is the user's turn: what keeps it in Needs Me, and the way to take the mark back.
struct MyTurnBanner: View {
    @Environment(AppStore.self) private var store
    let pr: RemotePR

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: Glyph.myTurn.symbol)
                .foregroundStyle(Glyph.myTurn.color)
                .bannerIcon()
            Text("My turn")
                .font(.callout.weight(.semibold))
            Text(explanation)
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button("Unmark as My Turn") { store.setMyTurn(false, for: pr) }
                .help("Unmark as My Turn (⇧⌘Y)")
        }
        .controlSize(.small)
        .bannerStrip(Glyph.myTurn.color, dense: true)
    }

    private var explanation: String {
        if pr.myTurnReason == .feedback, let feedback = pr.feedback {
            return "\(feedback.login) commented. Replying or pushing a commit unmarks it"
        }
        return "Pushing a commit unmarks it"
    }
}
