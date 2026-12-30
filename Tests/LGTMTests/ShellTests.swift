import Foundation
import Testing
@testable import LGTMApp
@testable import LGTMCore

struct ShellTests {
    // Closing its output before exiting is what let a cancelled wait read the status of a running process.
    @Test func cancellingWaitsForTheProcessInsteadOfCrashing() async throws {
        let task = Task { try await Shell.run(["sh", "-c", "exec >&- 2>&-; sleep 0.3"]) }
        task.cancel()
        #expect(try await task.value == "")
    }

    @Test func pathKeepsTheToolDirectoriesAfterTheLoginShells() {
        let entries = Shell.path.split(separator: ":").map(String.init)
        #expect(Set(Shell.fallbackPath).isSubset(of: entries))
        #expect(Set(entries).count == entries.count)
    }

    @Test func aLongInputNeitherBlocksNorCrashesOnAProcessThatQuits() async throws {
        let input = String(repeating: "x", count: 1_000_000)
        #expect(try await Shell.run(["cat"], stdin: input) == input)
        #expect(try await Shell.run(["true"], stdin: input) == "")
    }

    @Test func aTimeoutStopsTheProcess() async throws {
        let start = ContinuousClock.now
        await #expect(throws: Shell.TimedOut.self) { try await Shell.run(["sleep", "30"], timeout: .milliseconds(200)) }
        #expect(ContinuousClock.now - start < .seconds(10))
        #expect(try await Shell.run(["echo", "a"], timeout: .seconds(20)) == "a\n")
    }

    // More than the cooperative pool has threads: when their reads blocked it, nothing else ran until they exited.
    @Test func runningCommandsLeaveOtherTasksRunning() async throws {
        let commands = (0..<ProcessInfo.processInfo.activeProcessorCount * 2).map { _ in
            Task { try await Shell.run(["sleep", "30"], timeout: .seconds(1)) }
        }
        let start = ContinuousClock.now
        for command in commands { await #expect(throws: Shell.TimedOut.self) { try await command.value } }
        #expect(ContinuousClock.now - start < .seconds(20))
    }

    @Test func failureCarriesTheExitStatus() async {
        await #expect(throws: Shell.Failure.self) { try await Shell.run(["sh", "-c", "exit 3"]) }
    }
}
