import Foundation
import Testing
import TrailRuntime
import TrailToolCalls
@testable import TrailWorkspace

struct ScenarioWriterTests {
    @Test("Model → YAML → model is stable for every valid file")
    func roundTrip() throws {
        var tools = Set<String>()
        for url in ScenarioParserTests.validCases {
            let original = try ScenarioParser.parse(String(contentsOf: url, encoding: .utf8)).get()
            let yaml = try ScenarioWriter.yaml(original)
            let reparsed: Scenario
            switch ScenarioParser.parse(yaml) {
            case let .success(scenario): reparsed = scenario
            case let .failure(failure):
                Issue.record("\(url.lastPathComponent) canonical form does not parse: \(failure.diagnostics)\n\(yaml)")
                continue
            }
            #expect(reparsed == original, "\(url.lastPathComponent)\n\(yaml)")
            // Canonical is a fixed point.
            #expect(try ScenarioWriter.yaml(reparsed) == yaml)
            tools.formUnion(original.steps.map(\.tool))
        }
        #expect(tools == Set(ToolCallTools.names))
    }

    @Test("Canonical form: tool first, sorted flow arguments, typed-looking text quoted")
    func canonicalShape() throws {
        let scenario = try ScenarioParser.parse("""
        name: S
        app: a.b
        vars:
          NAME: Ada
          TOKEN: { secret: true }
        steps:
          - title: Save
            tap: { query: { role: button, label: Salvar } }
          - tap: { query: "no" }
          - go_back: {}
          - go_home
        """).get()
        let yaml = try ScenarioWriter.yaml(scenario)
        #expect(yaml == """
        # yaml-language-server: $schema=trail-scenario.schema.json
        name: S
        app: a.b
        vars:
          NAME: Ada
          TOKEN: {secret: true}
        steps:
        - tap: {query: {label: Salvar, role: button}}
          title: Save
        - tap: {query: "no"}
        - go_back
        - go_home

        """)
    }

    @Test("Run ids are canonical lowercase UUIDs; a path never is")
    func runIDs() {
        #expect(ScenarioRunStore.isValidRunID(UUID().uuidString.lowercased()))
        #expect(!ScenarioRunStore.isValidRunID("../../etc"))
        #expect(!ScenarioRunStore.isValidRunID(UUID().uuidString))
        #expect(throws: TrailError.self) {
            try ScenarioRunStore(root: FileManager.default.temporaryDirectory).read(runID: "../x")
        }
    }
}
