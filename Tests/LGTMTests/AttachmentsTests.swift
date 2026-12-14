import Foundation
import Testing
@testable import LGTMApp

struct AttachmentsTests {
    @Test func acceptsGitHubsTypesWithTheirLimits() {
        #expect(Attachments.kind(of: "Shot.PNG")?.contentType == "image/png")
        #expect(Attachments.kind(of: "a.jpeg")?.maxBytes == 10 * 1024 * 1024)
        #expect(Attachments.kind(of: "clip.mov")?.isVideo == true)
        #expect(Attachments.kind(of: "clip.mov")?.maxBytes == 100 * 1024 * 1024)
        #expect(Attachments.kind(of: "notes.pdf") == nil)
        #expect(Attachments.kind(of: "README") == nil)
    }

    @Test func imagesGetAltTextAndVideosABareURL() throws {
        let url = "https://github.com/user-attachments/assets/1"
        let image = try #require(Attachments.kind(of: "login.error[1].png"))
        #expect(Attachments.markdown(name: "login.error[1].png", url: url, kind: image) == "![login error\\[1\\]](\(url))")
        let video = try #require(Attachments.kind(of: "demo.mp4"))
        #expect(Attachments.markdown(name: "demo.mp4", url: url, kind: video) == url)
    }

    @Test func refusesWhatGitHubWouldBeforeUploading() async {
        await #expect(throws: Attachments.Failure.self) { try await Attachments.upload(Data([1]), name: "a.pdf", repo: "o/r") }
        await #expect(throws: Attachments.Failure.self) { try await Attachments.upload(Data(), name: "a.png", repo: "o/r") }
        let big = Data(count: 10 * 1024 * 1024 + 1)
        await #expect(throws: Attachments.Failure.self) { try await Attachments.upload(big, name: "a.png", repo: "o/r") }
    }
}
