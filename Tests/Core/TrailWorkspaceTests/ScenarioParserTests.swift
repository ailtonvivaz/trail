import Foundation
import Testing
import TrailRuntime
import TrailToolCalls
@testable import TrailWorkspace

struct ScenarioParserTests {
    static let fixtures = Bundle.module.url(forResource: "Fixtures", withExtension: nil)!
    static func files(_ directory: URL, extensions: Set<String>) -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return urls.filter { extensions.contains($0.pathExtension) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static var invalidCases: [URL] {
        files(fixtures.appendingPathComponent("invalid"), extensions: ["trail", "json"])
    }

    static var validCases: [URL] {
        files(fixtures.appendingPathComponent("valid"), extensions: ["trail", "json"])
    }

    func parse(_ url: URL) throws -> Result<Scenario, ScenarioValidationFailure> {
        try ScenarioParser.parse(String(contentsOf: url, encoding: .utf8))
    }

    @Test("Every file of the valid corpus parses")
    func validFilesParse() throws {
        #expect(Self.files(Self.fixtures.appendingPathComponent("valid"), extensions: ["trail"])
            .filter { $0.lastPathComponent.hasPrefix("example-") }.count == 4)
        for url in Self.validCases {
            if case let .failure(failure) = try parse(url) {
                Issue.record("\(url.lastPathComponent): \(failure.diagnostics.map(\.description))")
            }
        }
    }

    /// Each invalid file has a sidecar `.expect`: one `line:column fragment` per diagnostic it must
    /// report (`?` when only the fragment is checked).
    @Test("Every invalid file reports its error at the expected line:column")
    func invalidCorpus() throws {
        #expect(Self.invalidCases.count >= 23)
        for url in Self.invalidCases {
            let expectURL = url.deletingPathExtension().appendingPathExtension("expect")
            let expectations = try String(contentsOf: expectURL, encoding: .utf8)
                .split(separator: "\n")
                .map { line -> (String, String) in
                    let parts = line.split(separator: " ", maxSplits: 1)
                    return (String(parts[0]), String(parts[1]))
                }
            guard case let .failure(failure) = try parse(url) else {
                Issue.record("\(url.lastPathComponent): parsed, expected \(expectations)")
                continue
            }
            for (position, fragment) in expectations {
                let found = failure.diagnostics.contains { diagnostic in
                    (position == "?" || diagnostic.position.description == position)
                        && diagnostic.message.contains(fragment)
                }
                #expect(
                    found,
                    "\(url.lastPathComponent): expected \(position) \(fragment); got \(failure.diagnostics.map(\.description))"
                )
            }
        }
    }

    @Test("Plain scalars are true, false, null, numbers or text; never YAML 1.1 types")
    func rawScalars() throws {
        let scenario = try parse(Self.fixtures.appendingPathComponent("valid/raw-scalars.trail")).get()
        #expect(scenario.steps[0].call["tap"] == .object(["query": .string("no")]))
        #expect(scenario.steps[1].call["tap"] == .object(["query": .string("1.0")]))
        #expect(scenario.steps[3].call["type_text"] == .object(["text": .string("0x10")]))
    }

    @Test("A step keeps its tool, modifiers, summary and position")
    func steps() throws {
        let scenario = try parse(Self.fixtures.appendingPathComponent("valid/every-tool.trail")).get()
        #expect(scenario.steps.count == 25)
        #expect(Set(scenario.steps.map(\.tool)) == Set(ToolCallTools.names))
        let save = scenario.steps[5]
        #expect(save.tool == "tap")
        #expect(save.id == "save")
        #expect(save.title == "Save the form")
        #expect(save.summary == #"tap "Salvar""#)
        #expect(save.position == ScenarioSourcePosition(line: 16, column: 5))
        #expect(scenario.vars == [
            ScenarioVariable(name: "QUERY", defaultValue: "pão"),
            ScenarioVariable(name: "TOKEN"),
            ScenarioVariable(name: "EMPTY", defaultValue: ""),
            ScenarioVariable(name: "NONE"),
        ])
        #expect(scenario.usedVariables == ["QUERY", "TOKEN"])
        #expect(scenario.erasesDataFor == ["com.example.app"])
    }

    @Test("A step without applicationId acts on the scenario's app")
    func applicationDefault() throws {
        let scenario = try ScenarioParser.parse("""
        name: S
        app: com.example.app
        steps:
          - launch_app: {}
          - launch_app: { applicationId: com.example.other }
          - tap: { query: Save }
        """).get()
        #expect(scenario.steps[0].callWithDefaults(app: scenario.app)["launch_app"] == .object(["applicationId": .string("com.example.app")]))
        #expect(scenario.steps[1].callWithDefaults(app: scenario.app)["launch_app"] == .object(["applicationId": .string("com.example.other")]))
        #expect(scenario.steps[2].callWithDefaults(app: scenario.app) == scenario.steps[2].call)
    }

    @Test("JSON reads through the same path")
    func jsonInput() throws {
        let json = #"{"name": "J", "app": "a.b", "steps": [{"tap": {"query": {"label": "Entrar", "role": "button"}}}, {"go_back": {}}]}"#
        let scenario = try ScenarioParser.parse(json).get()
        #expect(scenario.steps.map(\.tool) == ["tap", "go_back"])
    }

    @Test("Each step decodes with the Run's values in place")
    func decodedSteps() throws {
        let scenario = try ScenarioParser.parse("""
        name: S
        app: a.b
        vars:
          NAME: { secret: true }
        steps:
          - fill: { query: Name, text: "${NAME}" }
        """).get()
        let decoded = try scenario.decodedSteps(values: ["NAME": "Ada"])
        #expect(decoded.map(\.tool) == ["fill"])
        #expect(decoded[0].variables == ["NAME"])
        #expect(decoded[0].summary == #"fill "Name""#)
    }
}
