import Foundation
import Testing
import TrailRuntime
@testable import TrailWorkspace

struct ScenarioEnvironmentTests {
    let scenario = try! ScenarioParser.parse("""
    name: Env
    app: a.b
    env:
      EMAIL: { default: qa@example.com }
      PASSWORD: { required: true, secret: true }
      OPTIONAL: {}
    steps:
      - fill: { id: email, text: "${EMAIL}" }
      - fill: { id: password, text: "${PASSWORD}" }
    """).get()

    @Test("Provided values win over defaults; secrets go to the mask")
    func resolves() throws {
        let environment = try ScenarioEnvironment(scenario: scenario, provided: ["PASSWORD": "hunter2", "EMAIL": "me@example.com"])
        #expect(environment.values == ["EMAIL": "me@example.com", "PASSWORD": "hunter2"])
        #expect(environment.mask.apply("typed hunter2 into password") == "typed •••• into password")
    }

    @Test("Required without a value, and undeclared names, are refused")
    func refuses() {
        #expect(throws: TrailError.self) { try ScenarioEnvironment(scenario: scenario, provided: [:]) }
        #expect(throws: TrailError.self) {
            try ScenarioEnvironment(scenario: scenario, provided: ["PASSWORD": "p", "OTHER": "x"])
        }
    }

    @Test("A used variable needs a value even when not required")
    func usedNeedsValue() throws {
        let scenario = try ScenarioParser.parse("""
        name: Env
        app: a.b
        env:
          QUERY: {}
        steps:
          - type: "${QUERY}"
        """).get()
        #expect(throws: TrailError.self) { try ScenarioEnvironment(scenario: scenario, provided: [:]) }
    }

    @Test("The longest secret is hidden whole")
    func maskOrder() {
        let mask = ScenarioSecretMask(secrets: ["abc", "abcdef", ""])
        #expect(mask.apply("xabcdefx abc") == "x••••x ••••")
    }

    @Test("A secret is hidden in JSON too, escaped or not")
    func maskJSONEscaped() throws {
        let secret = "p\"a\\ss"
        let mask = ScenarioSecretMask(secrets: [secret])
        let json = String(decoding: try JSONEncoder().encode(["value": secret]), as: UTF8.self)
        #expect(!mask.apply(json).contains("p\\\"a"))
        #expect(mask.apply(json).contains(ScenarioSecretMask.placeholder))
    }
}
