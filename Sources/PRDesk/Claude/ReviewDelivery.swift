import AppKit
import Foundation

enum DeliveryResult: Hashable, Sendable {
    case sentToSession(String)      // session id
    case copiedToClipboard

    var statusText: String {
        switch self {
        case .sentToSession(let id): "Sent to Claude session \(id.prefix(8))"
        case .copiedToClipboard: "Copied — paste into the session"
        }
    }
}

/// Gets a formatted review to the Claude session that owns the branch.
protocol ReviewDelivery: Sendable {
    func deliver(_ message: String, to trial: ReviewContext) async throws -> DeliveryResult
}

enum ReviewDeliveries {
    /// The delivery the review window uses.
    @MainActor static var current: any ReviewDelivery = ClipboardDelivery()
}

/// Fallback: puts the message on the pasteboard for the user to paste into the session.
struct ClipboardDelivery: ReviewDelivery {
    func deliver(_ message: String, to trial: ReviewContext) async throws -> DeliveryResult {
        await MainActor.run {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(message, forType: .string)
        }
        return .copiedToClipboard
    }
}

/// Runs a headless turn on the session with `claude -p --resume`. Not the default: a live desktop session won't see it.
struct ResumeDelivery: ReviewDelivery {
    func deliver(_ message: String, to trial: ReviewContext) async throws -> DeliveryResult {
        guard let sessionId = trial.sessionId else { throw ReviewError.noSession }
        try await Shell.run(["claude", "-p", "--resume", sessionId], in: trial.workingDirectory, stdin: message)
        return .sentToSession(sessionId)
    }
}
