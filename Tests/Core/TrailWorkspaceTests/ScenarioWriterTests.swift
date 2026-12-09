import Foundation
import Testing
import TrailRuntime
@testable import TrailWorkspace

struct ScenarioWriterTests {
    @Test("Model → YAML → model is stable for every verb and every valid file")
    func roundTrip() throws {
        var verbs = Set<ScenarioVerb>()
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
            verbs.formUnion(original.steps.map(\.action.verb))
        }
        #expect(verbs == Set(ScenarioVerb.allCases))
    }

    @Test("Canonical form uses the short form and quotes typed-looking text")
    func canonicalShape() throws {
        let scenario = Scenario(
            name: "S",
            app: "a.b",
            steps: [
                ScenarioStep(.tap(ScenarioQuery(value: ScenarioText("Salvar")))),
                ScenarioStep(.tap(ScenarioQuery(value: ScenarioText("no")))),
                ScenarioStep(.back),
                ScenarioStep(.tap(ScenarioQuery(label: ScenarioText("Entrar"), role: .button)), title: "Entrar"),
            ]
        )
        let yaml = try ScenarioWriter.yaml(scenario)
        #expect(yaml == """
        name: S
        app: a.b
        steps:
        - tap: Salvar
        - tap: "no"
        - back
        - tap: {label: Entrar, role: button}
          title: Entrar

        """)
    }

    @Test("type needs text in both forms; only fill takes empty text (clear)")
    func emptyText() {
        for source in ["type: \"\"", "type: { text: \"\" }"] {
            let result = ScenarioParser.parse("name: S\napp: a.b\nsteps:\n  - \(source)\n")
            guard case .failure = result else {
                Issue.record("\(source) parsed")
                continue
            }
        }
        #expect(throws: Never.self) {
            _ = try ScenarioParser.parse("name: S\napp: a.b\nsteps:\n  - fill: { id: f, text: \"\" }\n").get()
        }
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
