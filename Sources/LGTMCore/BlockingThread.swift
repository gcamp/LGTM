import Foundation

/// Runs work that blocks, like a pipe read, on a thread of its own.
/// Swift's cooperative pool has one thread per core: a few blocked ones stall every other task, timeouts included.
public enum BlockingThread {
    public static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread { continuation.resume(returning: work()) }
        }
    }

    public static func run<T: Sendable>(throwing work: @escaping @Sendable () throws -> T) async throws -> T {
        try await run { Result(catching: work) }.get()
    }
}
