import Testing
@testable import TrailCommandLine

@Suite("Trail Biometrics CLI")
struct TrailBiometricsCommandTests {
    @Test("Biometrics exposes one explicit command for each operation")
    func commandSurface() async throws {
        let prompt = try await TrailCommand.asyncParseAsRoot([
            "biometrics", "prompt", "--device", "ios:one", "--json",
        ])
        let parsedPrompt = try #require(prompt as? BiometricsCommand.Prompt)
        #expect(parsedPrompt.device == "ios:one")
        #expect(parsedPrompt.json)

        #expect(try await TrailCommand.asyncParseAsRoot(["biometrics", "enrollment"])
            is BiometricsCommand.Enrollment)
        #expect(try await TrailCommand.asyncParseAsRoot(["biometrics", "enroll"])
            is BiometricsCommand.Enroll)
        #expect(try await TrailCommand.asyncParseAsRoot(["biometrics", "unenroll"])
            is BiometricsCommand.Unenroll)
        #expect(try await TrailCommand.asyncParseAsRoot(["biometrics", "match"])
            is BiometricsCommand.Match)
        #expect(try await TrailCommand.asyncParseAsRoot(["biometrics", "non-match"])
            is BiometricsCommand.NonMatch)
    }
}
