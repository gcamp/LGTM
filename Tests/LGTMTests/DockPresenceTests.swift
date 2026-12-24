import AppKit
import Testing
@testable import LGTMApp

@MainActor
struct DockPresenceTests {
    @MainActor
    final class PolicyLog {
        var policies: [NSApplication.ActivationPolicy] = []

        func record(_ policy: NSApplication.ActivationPolicy) {
            policies.append(policy)
        }
    }

    @Test func turnsRegularWithTheFirstWindowAndAccessoryAfterTheLast() {
        let log = PolicyLog()
        let presence = DockPresence(launchPolicy: .accessory, setPolicy: log.record)
        presence.windowOpened("main")
        presence.windowOpened("settings")
        presence.windowClosed("main")
        #expect(log.policies == [.regular])
        presence.windowClosed("settings")
        #expect(log.policies == [.regular, .accessory])
        #expect(!presence.isRegular)
    }

    @Test func ignoresRepeatedAppearAndStrayDisappear() {
        let log = PolicyLog()
        let presence = DockPresence(launchPolicy: .accessory, setPolicy: log.record)
        presence.windowClosed("main")
        presence.windowOpened("main")
        presence.windowOpened("main")
        presence.windowClosed("main")
        presence.windowClosed("main")
        presence.windowOpened("main")
        #expect(log.policies == [.regular, .accessory, .regular])
        #expect(presence.isRegular)
    }

    @Test func alwaysModeStaysRegularWithoutWindows() {
        let log = PolicyLog()
        let presence = DockPresence(launchPolicy: .accessory, setPolicy: log.record)
        presence.showsAlways = true
        presence.windowOpened("main")
        presence.windowClosed("main")
        #expect(log.policies == [.regular])
        #expect(presence.isRegular)
        presence.showsAlways = false
        #expect(log.policies == [.regular, .accessory])
    }

    @Test func leavingAlwaysModeWithAWindowOpenWaitsForItToClose() {
        let log = PolicyLog()
        let presence = DockPresence(launchPolicy: .accessory, setPolicy: log.record)
        presence.showsAlways = true
        presence.windowOpened("main")
        presence.showsAlways = false
        #expect(log.policies == [.regular])
        presence.windowClosed("main")
        #expect(log.policies == [.regular, .accessory])
    }

    @Test func launchesRegularAndTurnsAccessoryOnlyForMenuBarMode() {
        let log = PolicyLog()
        let presence = DockPresence(setPolicy: log.record)
        presence.showsAlways = true
        #expect(log.policies.isEmpty)
        presence.showsAlways = false
        #expect(log.policies == [.accessory])
    }

    @Test func withoutTheMenuBarTheDockIsAlwaysShown() {
        #expect(DockMode.effective(.whileWindowOpen, showsMenuBar: false) == .always)
        #expect(DockMode.effective(.whileWindowOpen, showsMenuBar: true) == .whileWindowOpen)
        #expect(DockMode.effective(.always, showsMenuBar: true) == .always)
    }

    @Test func badgesOnlyANonZeroCountWhenEnabled() {
        #expect(DockBadge.label(count: 3, enabled: true) == "3")
        #expect(DockBadge.label(count: 0, enabled: true) == nil)
        #expect(DockBadge.label(count: 3, enabled: false) == nil)
    }

    @MainActor
    final class LabelLog {
        var labels: [String?] = []

        func record(_ label: String?) {
            labels.append(label)
        }
    }

    /// Each default written used to leave one more recount behind, so every later change ran them all.
    @Test func recountsOncePerChangeHoweverManyDefaultsWereWritten() async throws {
        let store = AppStore(db: try TestDatabase.make())
        let hub = ReviewHub(store: store)
        let log = LabelLog()
        let badge = DockBadge(hub: hub, show: log.record)
        badge.follow()
        for _ in 0..<50 { NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: UserDefaults.standard) }
        store.localTrials = [trial("a")]
        try await Task.sleep(for: .milliseconds(100))
        #expect(log.labels.count == 2)
        store.localTrials.append(trial("b"))
        try await Task.sleep(for: .milliseconds(100))
        #expect(log.labels.count == 3)
    }

    private func trial(_ id: String) -> LocalTrial {
        LocalTrial(id: id, repoPath: "/r", worktreePath: "/r", branch: id, baseRef: "origin/main", title: id, body: "", createdAt: .now)
    }
}
