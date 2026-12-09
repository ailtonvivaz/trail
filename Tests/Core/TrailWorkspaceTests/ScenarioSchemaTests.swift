import Foundation
import Testing
import TrailRuntime
@testable import TrailWorkspace

struct ScenarioSchemaTests {
    @Test("One step branch per verb, closed objects, runtime enums")
    func shape() throws {
        guard case let .object(root) = ScenarioSchema.document(),
              case let .object(properties) = root["properties"],
              case let .object(steps) = properties["steps"],
              case let .object(items) = steps["items"],
              case let .array(branches) = items["oneOf"]
        else {
            Issue.record("unexpected schema shape")
            return
        }
        #expect(root["additionalProperties"] == false)
        #expect(root["required"] == ["name", "app", "steps"])
        #expect(branches.count == ScenarioVerb.allCases.count)
        let json = try String(decoding: ScenarioSchema.json(), as: UTF8.self)
        for role in PerceptionRole.allCases { #expect(json.contains("\"\(role.rawValue)\"")) }
        for verb in ScenarioVerb.allCases { #expect(json.contains("\"\(verb.rawValue)\"")) }
        // Round-trips as JSON.
        #expect(try JSONDecoder().decode(SchemaValue.self, from: ScenarioSchema.json()) == ScenarioSchema.document())
    }
}
