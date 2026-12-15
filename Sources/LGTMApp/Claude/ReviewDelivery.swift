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
        Pasteboard.copy(message)
    }
}

/// Delivers to the live session if there is one, else resumes the branch's session in the background,
/// else starts a new background session; copies the review to the clipboard only when all of that fails.
/// A session that is a T3 thread gets it through T3; a new one starts in the app the setting picks.
struct LiveSessionDelivery: ReviewDelivery {
    func deliver(_ message: String, to context: ReviewContext) async throws -> DeliveryResult {
        let live = LiveSessionRegistry.session(for: context)
        if let threadId = Self.thread(of: context, live: live) {
            do {
                return .background(try await sendToThread(threadId, message: message, context: context))
            } catch {
                // Resuming the thread's Claude session outside T3 would fork it, so stop here.
                return await fallBack(message, reason: "sending to T3 thread \(threadId): \(error.userMessage)")
            }
        }
        if let session = live {
            do {
                try await send(message, to: session)
                return .live(name: session.displayName, sessionId: session.sessionId, jobId: session.jobId)
            } catch {
                // Resuming a session that is running would fork it, so stop here.
                return await fallBack(message, reason: error.userMessage)
            }
        }
        var failures: [String] = []
        if let sessionId = context.sessionId {
            do {
                return .background(try await resume(sessionId, message: message, context: context))
            } catch {
                failures.append("resuming session \(sessionId.prefix(8)): \(error.userMessage)")
            }
        }
        do {
            return .background(try await startNew(message, context: context))
        } catch {
            failures.append("starting a new session: \(error.userMessage)")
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
        try LiveSessionRegistry.checkDeliverable(session)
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
        let name = "\(AppName.display) review of \(context.branch)"
        let clone = context.repoPath ?? directory
        switch AgentApp.preferred {
        case .claude:
            return try await BackgroundSessions.start(
                message: text, worktree: directory, branch: context.branch, clone: clone, name: name)
        case .t3:
            return try await T3Threads.start(message: text, worktree: directory, clone: clone, title: name, model: nil)
        }
    }

    /// The T3 thread behind the context's session, or behind the live session found for it, which T3 runs.
    static func thread(of context: ReviewContext, live: LiveSession?) -> String? {
        if let threadId = context.threadId { return threadId }
        if let sessionId = context.sessionId, let threadId = T3SessionMap.threadId(ofSession: sessionId) { return threadId }
        guard let live, live.entrypoint == LiveSession.t3Entrypoint else { return nil }
        return T3SessionMap.threadId(ofSession: live.sessionId)
    }

    private func sendToThread(_ threadId: String, message: String, context: ReviewContext) async throws -> BackgroundRun {
        _ = try await T3Threads.send(message, to: threadId)
        let sessionId = T3SessionMap.sessionId(ofThread: threadId) ?? context.sessionId
        return BackgroundRun(
            jobId: threadId, sessionId: sessionId, directory: context.workingDirectory ?? "", resumed: true, app: .t3)
    }

    private func fallBack(_ message: String, reason: String) async -> DeliveryResult {
        await ClipboardDelivery.copy(message)
        return .clipboard(reason: reason)
    }

    private static func existing(_ path: String) -> String? {
        FileManager.default.fileExists(atPath: path) ? path : nil
    }
}
