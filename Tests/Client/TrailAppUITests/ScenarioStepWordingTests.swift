import Foundation
import Testing
@testable import TrailAppUI
import TrailToolCalls

/// A new action or argument can't reach the apps without words of its own.
struct ScenarioStepWordingTests {
    @Test("Every action a Scenario runs has a sentence")
    func everyTool() {
        #expect(ScenarioStepWording.tools == Set(ToolCallTools.names))
    }

    @Test("Every argument of every action has a label, or is listed as shown raw", arguments: ToolCallTools.names)
    func everyArgument(tool: String) throws {
        let known = Set(ScenarioStepWording.labels.map(\.argument)).union(ScenarioStepWording.rawArguments)
        let arguments = try #require(ToolCallDecoder.argumentKeys(of: tool)).union(["timeout"])
        #expect(arguments.subtracting(known).isEmpty)
    }

    @Test("Every key the steps and failures use is in Trail Desktop's catalog, in every language")
    func catalog() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../..").standardizedFileURL
        let data = try Data(contentsOf: root.appending(path: "Apps/TrailDesktop/Resources/Localizable.xcstrings"))
        let strings = try #require((JSONSerialization.jsonObject(with: data) as? [String: Any])?["strings"] as? [String: Any])
        for name in ["ScenarioStepWording", "ScenarioFailureWording"] {
            let source = try String(contentsOf: root.appending(path: "Sources/Client/TrailAppUI/Scenario/\(name).swift"), encoding: .utf8)
            let keys = source.matches(of: /"(scenario\.[a-z_.]+)/).map { String($0.1) }
            #expect(!keys.isEmpty)
            for key in Set(keys) {
                let entry = strings.first { $0.key == key || $0.key.hasPrefix(key + " ") }?.value as? [String: Any]
                let languages = (entry?["localizations"] as? [String: Any])?.keys.sorted()
                #expect(languages == ["en", "pt-BR", "zh-Hans"], "\(key)")
            }
        }
    }
}
