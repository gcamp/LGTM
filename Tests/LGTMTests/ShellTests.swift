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

    @Test func failureCarriesTheExitStatus() async {
        await #expect(throws: Shell.Failure.self) { try await Shell.run(["sh", "-c", "exit 3"]) }
    }
}
