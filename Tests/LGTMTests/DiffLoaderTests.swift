import Testing
@testable import LGTMApp

struct DiffLoaderTests {
    @Test func generatedValuesKeepOnlyWhatGitattributesSays() {
        let output = "gen/x.ts\0linguist-generated\0set\0yarn.lock\0linguist-generated\0false\0y.ts\0linguist-generated\0unspecified\0"
        #expect(DiffLoader.generatedValues(checkAttr: output) == ["gen/x.ts": true, "yarn.lock": false])
        #expect(DiffLoader.generatedValues(checkAttr: "").isEmpty)
    }
}
