import Testing
import TrailClient
import TrailWorkspace

struct TrailScenarioFileLimitTests {
    @Test("The client reads at most the bytes the parser accepts")
    func clientAndParserShareTheCeiling() {
        #expect(TrailTextFile.maximumBytes == ScenarioLimits.sourceBytes)
    }
}
