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
