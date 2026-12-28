import Foundation
import Testing
@testable import LGTMApp

struct PhoneRenewalTests {
    @Test func theFirstCheckWaitsOnlyForTheNetwork() {
        #expect(PhoneRenewal.delay(lastCheck: nil, now: .now) == PhoneRenewal.settling)
    }

    @Test func wakingDoesNotBringTheNextCheckForward() {
        let now = ContinuousClock.now
        #expect(PhoneRenewal.delay(lastCheck: now - .seconds(3600), now: now) == .seconds(5 * 3600))
    }

    @Test func aCheckMissedDuringSleepRunsOnceTheNetworkIsBack() {
        let now = ContinuousClock.now
        #expect(PhoneRenewal.delay(lastCheck: now - .seconds(86400), now: now) == PhoneRenewal.settling)
    }
}
