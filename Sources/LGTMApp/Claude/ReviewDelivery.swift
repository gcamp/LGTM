import AppKit
import Foundation

enum DeliveryResult: Hashable, Sendable {
    case live(name: String, sessionId: String, jobId: String?)
    case background(BackgroundRun)
    case clipboard(reason: String)
}

/// Gets a formatted review to the Claude session that owns the branch.
protocol ReviewDelivery: Sendable {
    func deliver(_ message: String, to context: ReviewContext) async throws -> DeliveryResult
}

enum ReviewDeliveries {
    /// The delivery the review window uses.
    @MainActor static var current: any ReviewDelivery = LiveSessionDelivery()
}

/// Last resort: puts the message on the pasteboard for the user to paste into a session.
enum ClipboardDelivery {
    @MainActor static func copy(_ message: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(message, forType: .string)
    }
}

/// Delivers to the live session if there is one, else resumes the branch's session in the background,
/// else starts a new background session; copies the review to the clipboard only when all of that fails.
struct LiveSessionDelivery: ReviewDelivery {
    func deliver(_ message: String, to context: ReviewContext) async throws -> DeliveryResult {
        if let session = LiveSessionRegistry.session(for: context) {
            do {
                try await send(message, to: session)
                return .live(name: session.displayName, sessionId: session.sessionId, jobId: session.jobId)
            } catch {
                // Resuming a session that is running would fork it, so stop here.
                return await fallBack(message, reason: Self.describe(error))
            }
        }
        var failures: [String] = []
        if let sessionId = context.sessionId {
            do {
                return .background(try await resume(sessionId, message: message, context: context))
            } catch {
                failures.append("resuming session \(sessionId.prefix(8)): \(Self.describe(error))")
            }
        }
        do {
            return .background(try await startNew(message, context: context))
        } catch {
            failures.append("starting a new session: \(Self.describe(error))")
        }
        return await fallBack(message, reason: failures.joined(separator: "; "))
    }

    /// Live delivery only, without the fallbacks.
    @discardableResult
    func send(_ message: String, to context: ReviewContext) async throws -> LiveSession {
        let session = try LiveSessionRegistry.deliverableSession(for: context)
        try await PeerMessenger.send(message, to: session)
        return session
    }

    private func send(_ message: String, to session: LiveSession) async throws {
        guard session.peerProtocol == LiveSessionRegistry.supportedProtocol else {
            throw LiveSessionError.unsupportedProtocol(session.peerProtocol)
        }
        try await PeerMessenger.send(message, to: session)
    }

    private func resume(_ sessionId: String, message: String, context: ReviewContext) async throws -> BackgroundRun {
        let directory = SessionLocator.workingDirectory(of: sessionId).flatMap(Self.existing) ?? context.workingDirectory
        guard let directory else { throw BackgroundSessionError.noDirectory }
        let isJob = await BackgroundSessions.isBackgroundJob(sessionId)
        return try await BackgroundSessions.resume(sessionId, message: message, in: directory, isBackgroundJob: isJob)
    }

    private func startNew(_ message: String, context: ReviewContext) async throws -> BackgroundRun {
        guard let directory = context.workingDirectory else { throw BackgroundSessionError.noDirectory }
        let text = message + "\n\n" + ReviewFormatter.newSessionNote(for: context)
        return try await BackgroundSessions.start(
            message: text, worktree: directory, branch: context.branch, clone: context.repoPath ?? directory,
            name: "\(AppName.display) review of \(context.branch)")
    }

    private func fallBack(_ message: String, reason: String) async -> DeliveryResult {
        await ClipboardDelivery.copy(message)
        return .clipboard(reason: reason)
    }

    private static func existing(_ path: String) -> String? {
        FileManager.default.fileExists(atPath: path) ? path : nil
    }

    private static func describe(_ error: Error) -> String {
        if let failure = error as? Shell.Failure { return failure.message }
        return (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }
}
