import AppKit
import Testing
@testable import PRDesk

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
        let presence = DockPresence(setPolicy: log.record)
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
        let presence = DockPresence(setPolicy: log.record)
        presence.windowClosed("main")
        presence.windowOpened("main")
        presence.windowOpened("main")
        presence.windowClosed("main")
        presence.windowClosed("main")
        presence.windowOpened("main")
        #expect(log.policies == [.regular, .accessory, .regular])
        #expect(presence.isRegular)
    }
}
