import Foundation
import Testing
@testable import LGTMApp

struct ClaudeAppLauncherTests {
    @Test func linksTheSessionForTheDesktopAppToImport() {
        let url = ClaudeAppLauncher.resumeURL(sessionId: "B5C17166-5EE4-4055-A8A8-CDA49243E6DB")
        #expect(url?.absoluteString == "claude://resume?session=b5c17166-5ee4-4055-a8a8-cda49243e6db")
        #expect(ClaudeAppLauncher.resumeURL(sessionId: "2c4db6bf") == nil)
    }
}

struct BackgroundJobTests {
    @Test func onlyALiveBackgroundProcessHoldsTheSession() {
        let job = AgentEntry(pid: 42, id: "1b1e92f5", kind: "background", sessionId: "s1")
        #expect(job.isRunningJob(of: "s1"))
        #expect(!job.isRunningJob(of: "s2"))
        #expect(!AgentEntry(pid: nil, id: "1b1e92f5", kind: "background", sessionId: "s1").isRunningJob(of: "s1"))
        #expect(!AgentEntry(pid: 42, kind: "interactive", sessionId: "s1").isRunningJob(of: "s1"))
    }

    @Test func aJobBlockedBeforeItsProcessStartsIsBlockedNotGone() {
        #expect(AgentEntry(pid: nil, id: "723ad5c9", kind: "background", state: "blocked").backgroundState == .blocked)
        #expect(AgentEntry(pid: nil, id: "723ad5c9", kind: "background", state: "done").backgroundState == .gone)
    }
}
