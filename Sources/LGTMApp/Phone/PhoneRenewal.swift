import Foundation
import LGTMCore

/// Keeps the iPhone app from expiring: free provisioning lasts 7 days, and `renew-ios.sh`, bundled with the app, installs
/// a new profile over the network. Runs while a phone is paired and the Mac awake.
@MainActor
final class PhoneRenewal {
    /// Between two checks, whether the last one renewed, had nothing to do or couldn't reach the phone.
    nonisolated static let interval: Duration = .seconds(6 * 3600)
    /// Before a check that is already due, so waking or launching has the network back.
    nonisolated static let settling: Duration = .seconds(60)
    /// How old the phone's profile gets before it is replaced, leaving 4 days to reach the phone.
    static let minimumAgeInDays = 3

    private let script: String?
    private var lastCheck: ContinuousClock.Instant?
    private var loop: Task<Void, Never>?

    /// A build without the app bundle, like the tests', has no script and never renews.
    init(script: String? = Bundle.main.path(forResource: "renew-ios", ofType: "sh")) {
        self.script = script
    }

    func start() {
        guard loop == nil, let script else { return }
        loop = Task { await self.run(script) }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    /// How long to wait before the next check. Sleeping and waking don't bring it forward.
    nonisolated static func delay(lastCheck: ContinuousClock.Instant?, now: ContinuousClock.Instant) -> Duration {
        guard let lastCheck else { return settling }
        return max(settling, interval - (now - lastCheck))
    }

    private func run(_ script: String) async {
        while !Task.isCancelled {
            guard (try? await Task.sleep(for: Self.delay(lastCheck: lastCheck, now: .now))) != nil else { return }
            lastCheck = .now
            do {
                let output = try await Shell.run(
                    [script, "--if-older-than", String(Self.minimumAgeInDays)], timeout: .seconds(600))
                NSLog("LGTM: iPhone renewal: \(output.trimmingCharacters(in: .whitespacesAndNewlines))")
            } catch {
                NSLog("LGTM: iPhone renewal failed: \(error)")
            }
        }
    }
}
