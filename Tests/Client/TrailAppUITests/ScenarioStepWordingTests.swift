import Foundation
import Testing
@testable import TrailAppUI
import TrailClient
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

    @Test(
        "Every key a Scenario's steps, failures and controls use is in the catalog of each app that shows them, in every language",
        arguments: [
            // Trail Remote has no window for a Run: it never words a failure.
            ("TrailRemote", ["Scenario/ScenarioStepWording", "Scenario/ScenarioControlPill", "Scenario/ScenarioRunFollowing", "Device/DeviceCanvasModel"]),
            ("TrailDesktop", ["Scenario/ScenarioStepWording", "Scenario/ScenarioControlPill", "Scenario/ScenarioRunFollowing", "Device/DeviceCanvasModel", "Scenario/ScenarioFailureWording"]),
        ]
    )
    func catalog(app: String, files: [String]) throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../..").standardizedFileURL
        let data = try Data(contentsOf: root.appending(path: "Apps/\(app)/Resources/Localizable.xcstrings"))
        let strings = try #require((JSONSerialization.jsonObject(with: data) as? [String: Any])?["strings"] as? [String: Any])
        for file in files {
            let source = try String(contentsOf: root.appending(path: "Sources/Client/TrailAppUI/\(file).swift"), encoding: .utf8)
            let keys = source.matches(of: /"(scenario\.[a-z_.]+)/).map { String($0.1) }
            #expect(!keys.isEmpty)
            for key in Set(keys) {
                let entry = strings.first { $0.key == key || $0.key.hasPrefix(key + " ") }?.value as? [String: Any]
                let languages = (entry?["localizations"] as? [String: Any])?.keys.sorted()
                #expect(languages == ["en", "pt-BR", "zh-Hans"], "\(key)")
            }
        }
    }

    @Test("A value that names variables splits into text and names, in order")
    func variableParts() {
        #expect(ScenarioVariableText.parts("myapp://search?q=${QUERY}&page=${PAGE}") == [
            .text("myapp://search?q="), .variable("QUERY"), .text("&page="), .variable("PAGE"),
        ])
        #expect(ScenarioVariableText.parts("${EMAIL}") == [.variable("EMAIL")])
        #expect(ScenarioVariableText.parts("plain ${lower} text") == [.text("plain ${lower} text")])
    }

    @Test("A parameter keeps the written value only when it names a variable")
    func parameterTemplate() {
        let fill = ScenarioStepWording(tool: "fill", arguments: ["query": .string("E-mail"), "text": .string("${EMAIL}")])
        #expect(fill.parameters.first { $0.id == "text" }?.template == "${EMAIL}")
        let typed = ScenarioStepWording(tool: "fill", arguments: ["query": .string("E-mail"), "text": .string("ada@example.com")])
        #expect(typed.parameters.allSatisfy { $0.template == nil })
    }

    @Test("Every limit the contract names has its own sentence; tooLarge without one stays generic")
    func everyLimit() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../..").standardizedFileURL
        let contract = try String(contentsOf: root.appending(path: "Contracts/openapi.yaml"), encoding: .utf8)
        let schema = try #require(contract.firstRange(of: "    ScenarioLimit:\n").map { contract[$0.upperBound...] })
        let list = try #require(schema.firstMatch(of: /enum: \[([^\]]+)\]/)?.1)
        let kinds = list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(kinds.count == 7)
        var keys: Set<String> = []
        for kind in kinds {
            let key = try ScenarioFailureWording.diagnostic(Self.tooLarge(kind: kind)).key
            #expect(key.hasPrefix("scenario.error.too_large."), "\(kind)")
            keys.insert(key)
        }
        #expect(keys.count == kinds.count)
        #expect(try ScenarioFailureWording.diagnostic(Self.tooLarge(kind: nil)).key == "scenario.error.other")
    }

    static func tooLarge(kind: String?) throws -> TrailScenarioDiagnostic {
        let limit = kind.map { #","limit":{"kind":"\#($0)","maximum":64}"# } ?? ""
        let json = #"{"line":1,"column":1,"path":"","code":"tooLarge","message":"m"\#(limit)}"#
        return try JSONDecoder().decode(TrailScenarioDiagnostic.self, from: Data(json.utf8))
    }
}
