import AppKit
import Foundation
import os

enum DeliveryResult: Hashable, Sendable {
    case sentToSession(name: String, sessionId: String)
    case copiedToClipboard(reason: String)

    var statusText: String {
        switch self {
        case .sentToSession(let name, _): "Sent to session \(name)"
        case .copiedToClipboard(let reason): "Copied to clipboard — \(reason)"
        }
    }
}

/// Gets a formatted review to the Claude session that owns the branch.
protocol ReviewDelivery: Sendable {
    func deliver(_ message: String, to context: ReviewContext) async throws -> DeliveryResult
}

enum ReviewDeliveries {
    /// The delivery the review window uses.
    @MainActor static var current: any ReviewDelivery = LiveSessionDelivery()
}

/// Fallback: puts the message on the pasteboard for the user to paste into the session.
struct ClipboardDelivery: ReviewDelivery {
    var reason = "paste it into the session"

    func deliver(_ message: String, to context: ReviewContext) async throws -> DeliveryResult {
        await MainActor.run {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(message, forType: .string)
        }
        return .copiedToClipboard(reason: reason)
    }
}

/// Sends the review straight into the running Claude Code session; copies it to the clipboard when that fails.
struct LiveSessionDelivery: ReviewDelivery {
    func deliver(_ message: String, to context: ReviewContext) async throws -> DeliveryResult {
        do {
            let session = try await send(message, to: context)
            return .sentToSession(name: session.displayName, sessionId: session.sessionId)
        } catch {
            let reason = (error as? LocalizedError)?.errorDescription ?? "couldn't reach the session"
            return try await ClipboardDelivery(reason: reason).deliver(message, to: context)
        }
    }

    /// Live delivery only, without the clipboard fallback.
    @discardableResult
    func send(_ message: String, to context: ReviewContext) async throws -> LiveSession {
        let session = try LiveSessionRegistry.deliverableSession(for: context)
        try await PeerMessenger.send(message, to: session)
        return session
    }
}

/// Reopens a session that isn't running in the Claude desktop app, then delivers to it once it registers.
enum ClaudeAppLauncher {
    static let registrationTimeout: Duration = .seconds(20)

    /// Whether the session behind `context` is known but not running anywhere.
    static func canReopen(_ context: ReviewContext) -> Bool {
        guard let sessionId = context.sessionId else { return false }
        return !LiveSessionRegistry.sessions().contains { $0.sessionId == sessionId }
    }

    static func openAndDeliver(_ message: String, to context: ReviewContext) async throws -> DeliveryResult {
        guard let sessionId = context.sessionId else { throw ReviewError.noSession }
        // Resuming a session that is already running would fork it; deliver to the running one instead.
        if let running = LiveSessionRegistry.sessions().first(where: { $0.sessionId == sessionId }) {
            try await PeerMessenger.send(message, to: running)
            return .sentToSession(name: running.displayName, sessionId: running.sessionId)
        }
        let existingPids = Set(LiveSessionRegistry.sessions().map(\.pid))
        // Not awaited: if the CLI lingers after handing off to the app, the registry poll still runs.
        let launchFailure = OSAllocatedUnfairLock<Shell.Failure?>(initialState: nil)
        let directory = context.workingDirectory
        Task.detached {
            do {
                try await Shell.run(["claude", "--desktop", "--resume", sessionId], in: directory)
            } catch {
                let failure = error as? Shell.Failure ?? Shell.Failure(command: "claude --desktop", status: -1, stderr: "\(error)")
                launchFailure.withLock { $0 = failure }
            }
        }

        let deadline = ContinuousClock.now + registrationTimeout
        while ContinuousClock.now < deadline {
            if let failure = launchFailure.withLock({ $0 }) { throw failure }
            if let session = resumedSession(sessionId: sessionId, directory: context.workingDirectory, excluding: existingPids),
               session.peerProtocol == LiveSessionRegistry.supportedProtocol {
                try await PeerMessenger.send(message, to: session)
                return .sentToSession(name: session.displayName, sessionId: session.sessionId)
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        return try await ClipboardDelivery(reason: "the Claude app didn't open the session in time").deliver(message, to: context)
    }

    /// The resumed session: same id, or a new process in the same directory in case resuming assigned a new id.
    private static func resumedSession(sessionId: String, directory: String?, excluding existingPids: Set<Int32>) -> LiveSession? {
        let sessions = LiveSessionRegistry.sessions()
        if let match = sessions.first(where: { $0.sessionId == sessionId }) { return match }
        guard let directory = directory.map(LiveSessionRegistry.canonicalPath) else { return nil }
        let fresh = sessions.filter { !existingPids.contains($0.pid) && LiveSessionRegistry.canonicalPath($0.cwd) == directory }
        return fresh.count == 1 ? fresh[0] : nil
    }
}
