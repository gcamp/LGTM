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

/// To a T3 thread through T3, else the live session, else resumes the branch's Claude session (only when the setting
/// picks Claude) or starts one in the app the setting picks; copies the review to the clipboard only when all that fails.
struct LiveSessionDelivery: ReviewDelivery {
    func deliver(_ message: String, to context: ReviewContext) async throws -> DeliveryResult {
        let live = LiveSessionRegistry.session(for: context)
        let thread: String?
        do {
            thread = try Self.thread(of: context, live: live)
        } catch {
            // Not knowing whether T3 runs the session, resuming it could fork a thread.
            return await fallBack(message, reason: "reading T3 Code's threads: \(error.userMessage)")
        }
        if thread == nil, Self.isRunByT3(context, live: live) {
            return await fallBack(message, reason: LiveSessionError.runByT3.userMessage)
        }
        if let threadId = thread {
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
        // With T3 picked, a Claude session resumed here would run in the Claude app, so start a T3 thread instead.
        if AgentApp.preferred == .claude, let sessionId = context.sessionId {
            do {
                return .background(try await resume(sessionId, message: message, context: context))
            } catch {
                failures.append("resuming session \(sessionId.prefix(8)): \(error.userMessage)")
            }
        }
        do {
            return .background(try await startNew(message, context: context))
        } catch {
            let what = AgentApp.preferred == .t3 ? "a T3 Code thread" : "a new session"
            failures.append("starting \(what): \(error.userMessage)")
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

    /// Works in a worktree on the branch, as quick actions do: the session's own directory may be the main checkout,
    /// on another branch, which T3 refuses.
    private func startNew(_ message: String, context: ReviewContext) async throws -> BackgroundRun {
        guard let found = context.repoPath ?? context.workingDirectory else { throw BackgroundSessionError.noDirectory }
        let clone = FilePaths.canonical(found)
        let plan = try await Worktrees.resolveDirectory(
            branch: context.branch, clone: clone, pushesToOrigin: context.pullRequest != nil)
        let directory = try await Worktrees.materialize(plan, clone: clone)
        let text = message + "\n\n" + ReviewFormatter.newSessionNote(for: context, localBranch: plan.branch)
        let name = "\(AppName.display) review of \(context.branch)"
        return try await AgentApp.preferred.start(
            message: text, worktree: directory, branch: plan.branch, clone: clone, name: name, model: nil)
    }

    /// The T3 thread behind the context's session, or behind the live session found for it, which T3 runs.
    static func thread(of context: ReviewContext, live: LiveSession?) throws -> String? {
        if let threadId = context.threadId { return threadId }
        if let sessionId = context.sessionId, let threadId = try T3SessionMap.threadId(ofSession: sessionId) { return threadId }
        guard let live, live.entrypoint == LiveSession.t3Entrypoint else { return nil }
        return try T3SessionMap.threadId(ofSession: live.sessionId)
    }

    /// T3 started the session, by its registry entry or its transcript, even if its thread is gone from T3.
    static func isRunByT3(_ context: ReviewContext, live: LiveSession?) -> Bool {
        live?.entrypoint == LiveSession.t3Entrypoint
            || context.sessionId.flatMap(SessionLocator.entrypoint(of:)) == LiveSession.t3Entrypoint
    }

    private func sendToThread(_ threadId: String, message: String, context: ReviewContext) async throws -> BackgroundRun {
        _ = try await T3Threads.sendReview(message, to: threadId)
        let sessionId = (try? T3SessionMap.sessionId(ofThread: threadId)) ?? context.sessionId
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
