import Foundation
import Testing
import TrailRuntime
import TrailToolCalls
@testable import TrailWorkspace

struct ScenarioSchemaTests {
    @Test("One closed step branch per tool, with that tool's argument keys")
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
        #expect(branches.count == ToolCallTools.names.count + 1)
        guard case let .object(bare)? = branches.last, case let .array(bareTools)? = bare["enum"] else {
            Issue.record("no branch for a step written as the tool's name")
            return
        }
        #expect(bareTools.contains("go_home"))
        #expect(bareTools.contains("launch_app"))
        #expect(!bareTools.contains("tap"))
        for (tool, branch) in zip(ToolCallTools.names, branches) {
            guard case let .object(fields) = branch,
                  case let .object(stepProperties) = fields["properties"],
                  case let .object(arguments) = stepProperties[tool],
                  case let .object(argumentProperties) = arguments["properties"]
            else {
                Issue.record("\(tool): unexpected branch")
                continue
            }
            #expect(fields["required"] == .array([.string(tool)]))
            #expect(Set(argumentProperties.keys) == ToolCallDecoder.argumentKeys(of: tool))
        }
        let json = try String(decoding: ScenarioSchema.json(), as: UTF8.self)
        for role in PerceptionRole.allCases { #expect(json.contains("\"\(role.rawValue)\"")) }
        #expect(try JSONDecoder().decode(SchemaValue.self, from: ScenarioSchema.json()) == ScenarioSchema.document())
    }
}
