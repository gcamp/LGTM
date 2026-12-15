import Foundation
import Testing
@testable import LGTMApp
@testable import LGTMCore

struct ErrorMessageTests {
    @Test func ghFailuresSayHowToFixTheSetup() {
        let loggedOut = Shell.Failure(command: "gh api graphql", status: 4, stderr: "To get started, run: gh auth login")
        #expect(loggedOut.userMessage == "gh is not logged in. Run `gh auth login`.")
        let missing = Shell.Failure(command: "gh api graphql", status: 127, stderr: "env: gh: No such file")
        #expect(missing.userMessage == "gh was not found. Install it with `brew install gh`.")
        #expect(Shell.Failure(command: "git fetch", status: 127, stderr: "env: git: No such file").userMessage
            == "env: git: No such file")
    }

    @Test func otherErrorsUseTheirOwnText() {
        #expect(Attachments.Failure("too big").userMessage == "too big")
        #expect(ReviewError.nothingToSend.userMessage == "Add a comment or an overall note before sending.")
        let ns = NSError(domain: "X", code: 1, userInfo: [NSLocalizedDescriptionKey: "readable"])
        #expect(ns.userMessage == "readable")
    }

    @Test func recognizesAPersonalAccountEitherWay() {
        let text = "Could not resolve to an Organization with the login of 'me'."
        #expect(ReviewerClient.isNotAnOrganization(GitHubError.graphQL(text)))
        #expect(ReviewerClient.isNotAnOrganization(Shell.Failure(command: "gh api graphql", status: 1, stderr: "GraphQL: \(text)")))
        #expect(!ReviewerClient.isNotAnOrganization(GitHubError.graphQL("rate limited")))
    }
}
