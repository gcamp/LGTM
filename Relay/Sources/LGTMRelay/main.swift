import Foundation
import RelayCore

// Configured by LGTM_RELAY_HOST, LGTM_RELAY_PORT, LGTM_RELAY_DB, LGTM_RELAY_RESULT_DAYS and LGTM_RELAY_STALE_DAYS.
let configuration = RelayConfiguration(environment: ProcessInfo.processInfo.environment)
try await Relay.application(configuration).runService()
