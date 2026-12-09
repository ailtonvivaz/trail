import Foundation
import Testing
import TrailRuntime
@testable import TrailWorkspace

struct ScenarioParserTests {
    static let fixtures = Bundle.module.url(forResource: "Fixtures", withExtension: nil)!
    static func files(_ directory: URL, extensions: Set<String>) -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return urls.filter { extensions.contains($0.pathExtension) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static var invalidCases: [URL] {
        files(fixtures.appendingPathComponent("invalid"), extensions: ["trailscn", "json"])
    }

    static var validCases: [URL] {
        files(fixtures.appendingPathComponent("valid"), extensions: ["trailscn", "json"])
    }

    func parse(_ url: URL) throws -> Result<Scenario, ScenarioValidationFailure> {
        try ScenarioParser.parse(String(contentsOf: url, encoding: .utf8))
    }

    @Test("Every file of the valid corpus parses")
    func validFilesParse() throws {
        #expect(Self.files(Self.fixtures.appendingPathComponent("valid"), extensions: ["trailscn"])
            .filter { $0.lastPathComponent.hasPrefix("example-") }.count == 3)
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
        #expect(Self.invalidCases.count >= 25)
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

    @Test("Scalars are read as raw text, never YAML 1.1 types")
    func rawScalars() throws {
        let scenario = try parse(Self.fixtures.appendingPathComponent("valid/raw-scalars.trailscn")).get()
        #expect(scenario.steps[0].action == .tap(ScenarioQuery(value: ScenarioText("no"))))
        #expect(scenario.steps[1].action == .tap(ScenarioQuery(value: ScenarioText("1.0"))))
        #expect(scenario.steps[3].action == .type(nil, text: ScenarioText("0x10")))
    }

    @Test("Short and long forms build the same action")
    func shortForms() throws {
        let scenario = try parse(Self.fixtures.appendingPathComponent("valid/every-verb.trailscn")).get()
        #expect(scenario.steps.count == 31)
        #expect(scenario.steps[0].action == .launch(app: nil, clearState: false, relaunch: false))
        #expect(scenario.steps[8].id == "save")
        #expect(scenario.steps[8].timeout?.milliseconds == 1500)
        #expect(scenario.steps[8].position == ScenarioSourcePosition(line: 18, column: 5))
        #expect(scenario.steps[22].action == .scroll(until: nil, direction: .auto, within: nil, maxSwipes: nil))
        #expect(scenario.steps[23].action == .scroll(until: nil, direction: .down, within: nil, maxSwipes: nil))
        #expect(scenario.env.map(\.name) == ["QUERY", "TOKEN", "EMPTY"])
        #expect(scenario.env[1].secret && scenario.env[1].required)
    }

    @Test("JSON reads through the same path")
    func jsonInput() throws {
        let json = #"{"name": "J", "app": "a.b", "steps": [{"tap": {"label": "Entrar", "role": "button"}}, "back"]}"#
        let scenario = try ScenarioParser.parse(json).get()
        #expect(scenario.steps.map(\.action.verb) == [.tap, .back])
    }

    @Test("Variables split into parts and resolve")
    func scenarioText() throws {
        let text = ScenarioText(parsing: "a${USER}b${lower}$c")
        #expect(text.variables == ["USER"])
        #expect(text.description == "a${USER}b${lower}$c")
        #expect(try text.resolved(["USER": "x"]) == "axb${lower}$c")
    }
}
