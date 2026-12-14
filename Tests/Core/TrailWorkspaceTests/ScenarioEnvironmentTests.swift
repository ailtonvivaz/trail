import Foundation
import Testing
import TrailRuntime
@testable import TrailWorkspace

struct ScenarioEnvironmentTests {
    let scenario = try! ScenarioParser.parse("""
    name: Env
    app: a.b
    vars:
      EMAIL: qa@example.com
      PASSWORD: { secret: true }
    steps:
      - fill: { query: Email, text: "${EMAIL}" }
      - fill: { query: Password, text: "${PASSWORD}" }
    """).get()

    @Test("Provided values win over defaults; secrets go to the mask")
    func resolves() throws {
        let environment = try ScenarioEnvironment(scenario: scenario, provided: ["PASSWORD": "hunter2", "EMAIL": "me@example.com"])
        #expect(environment.values == ["EMAIL": "me@example.com", "PASSWORD": "hunter2"])
        #expect(environment.mask.apply("typed hunter2 into password") == "typed •••• into password")
        #expect(!environment.mask.reveals("me@example.com"))
    }

    @Test("A variable without a default needs a value; an undeclared name is refused")
    func refuses() {
        #expect(throws: TrailError.self) { try ScenarioEnvironment(scenario: scenario, provided: [:]) }
        #expect(throws: TrailError.self) {
            try ScenarioEnvironment(scenario: scenario, provided: ["PASSWORD": "p", "OTHER": "x"])
        }
    }
}
