import Foundation
import Testing
import TrailRuntime
import TrailToolCalls
@testable import TrailWorkspace
import Yams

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

    @Test("A step keeps its arguments and its text in the file, without the next step's comments")
    func stepSource() throws {
        let scenario = try ScenarioParser.parse("""
        name: Source
        app: com.example.app
        steps:
          - title: Open the form
            tap:
              query: Form
            timeout: 5s
          # About the next one.
          - go_back
        """).get()
        #expect(scenario.steps.map(\.source) == [
            "- title: Open the form\n  tap:\n    query: Form\n  timeout: 5s",
            "- go_back",
        ])
        #expect(scenario.steps[0].arguments == ["query": .string("Form"), "timeout": .string("5s")])
        #expect(scenario.steps[1].arguments.isEmpty)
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

    // MARK: Hostile files

    static func failure(_ source: String) -> ScenarioValidationFailure? {
        if case let .failure(failure) = ScenarioParser.parse(source) { return failure }
        return nil
    }

    static func scenario(vars: String = "", steps: String = "  - go_home") -> String {
        "name: S\napp: a.b\n\(vars)steps:\n\(steps)\n"
    }

    @Test("Two variable names that Yams tags apart but the file means as one are a duplicate key", arguments: [
        ("TRUE", #""TRUE""#), ("YES", #""YES""#), ("NO", #""NO""#), ("ON", #""ON""#), ("OFF", #""OFF""#), ("NULL", #""NULL""#),
    ])
    func duplicateVariableAcrossTags(first: String, second: String) throws {
        let source = Self.scenario(vars: "vars:\n  \(first): a\n  \(second): b\n")
        let failure = try #require(Self.failure(source))
        #expect(failure.diagnostics.contains {
            $0.code == .duplicateKey && $0.position == ScenarioSourcePosition(line: 5, column: 3)
        })
    }

    @Test("A repeated key in a step's arguments is reported at the second one")
    func duplicateArgument() throws {
        let source = Self.scenario(steps: "  - tap: { query: a, !!str query: b }")
        let failure = try #require(Self.failure(source))
        #expect(failure.diagnostics.contains { $0.code == .duplicateKey })
    }

    @Test("Anchors and aliases are refused at their line and column, before the tree is built")
    func anchorsAndAliases() throws {
        let anchor = try #require(Self.failure(Self.scenario(vars: "vars:\n  A: &a x\n")))
        #expect(anchor.diagnostics.first?.position == ScenarioSourcePosition(line: 4, column: 6))
        #expect(anchor.diagnostics.first?.message.contains("anchors") == true)
        let alias = try #require(Self.failure(Self.scenario(vars: "vars:\n  A: x\n  B: *a\n")))
        #expect(alias.diagnostics.first?.position == ScenarioSourcePosition(line: 5, column: 6))
        #expect(alias.diagnostics.first?.message.contains("aliases") == true)
    }

    @Test("Nested aliases cannot grow the tree: the file is refused as text")
    func nestedAliases() throws {
        var lines = ["name: S", "app: a.b", "vars:", "  L0: &l0 [x, x, x, x, x, x, x, x, x, x]"]
        for level in 1...12 {
            lines.append("  L\(level): &l\(level) [\((0..<10).map { _ in "*l\(level - 1)" }.joined(separator: ", "))]")
        }
        lines += ["steps:", "  - go_home"]
        let failure = try #require(Self.failure(lines.joined(separator: "\n")))
        #expect(failure.diagnostics.count == 1)
        #expect(failure.diagnostics[0].position == ScenarioSourcePosition(line: 4, column: 7))
    }

    @Test("An alias used as a mapping key cannot make the key check explode")
    func aliasAsKey() throws {
        let failure = try #require(Self.failure("name: S\napp: a.b\nsteps:\n  - ? *x\n    : 1\n"))
        #expect(failure.diagnostics.first?.message.contains("aliases") == true)
    }

    @Test("& and * that are text stay valid: quoted, inside a word, in a block scalar, in a comment")
    func ampersandAndStarAsText() throws {
        let source = """
        name: Fish & *chips*
        description: |
          Use *bold* and &anchor-looking text here.
            - not a list
        app: a.b
        vars:
          Q: "*star"
          R: 'it''s &here'
        steps:
          - tap: { query: "&x" } # *comment
          - tap: { query: a*b }
          - tap: { query: 'say "*"' }
        """
        let scenario = try ScenarioParser.parse(source).get()
        #expect(scenario.steps.count == 3)
        #expect(scenario.description == "Use *bold* and &anchor-looking text here.\n  - not a list\n")
    }

    // MARK: Gaps in the text scan, and the work limit behind it

    @Test("A block scalar header alone on its line does not hide the lines after the scalar")
    func blockScalarHeaderOnItsOwnLine() throws {
        let source = "name: S\napp: a.b\ndescription:\n  |\n  text\nvars:\n  A: &a x\nsteps:\n  - go_home\n"
        let failure = try #require(Self.failure(source))
        #expect(failure.diagnostics.first?.position == ScenarioSourcePosition(line: 7, column: 6))
        #expect(failure.diagnostics.first?.message.contains("anchors") == true)
    }

    @Test("One leading byte order mark is accepted; the same file without it reads the same")
    func leadingByteOrderMark() throws {
        let plain = Self.scenario()
        let withMark = try ScenarioParser.parse("\u{FEFF}" + plain).get()
        #expect(withMark == (try ScenarioParser.parse(plain).get()))
        let failure = try #require(Self.failure("\u{FEFF}" + Self.scenario(vars: "vars:\n  A: &a x\n")))
        #expect(failure.diagnostics.first?.position == ScenarioSourcePosition(line: 4, column: 6))
    }

    @Test("A byte order mark after the start is refused at its position, whatever follows it")
    func byteOrderMarkInTheMiddle() throws {
        let source = "name: S\napp: a.b\nvars:\n  A: x\n\u{FEFF}  B: &a x\nsteps:\n  - go_home\n"
        let failure = try #require(Self.failure(source))
        #expect(failure.diagnostics.map(\.position) == [ScenarioSourcePosition(line: 5, column: 1)])
        #expect(failure.diagnostics.first?.message.contains("U+FEFF") == true)
        let twice = try #require(Self.failure("\u{FEFF}\u{FEFF}" + Self.scenario()))
        #expect(twice.diagnostics.map(\.position) == [ScenarioSourcePosition(line: 1, column: 1)])
    }

    @Test("More asterisks than the limit are refused before Yams composes, whatever the scan reads")
    func asteriskBudget() throws {
        // A leading space: a `*` right after the quote starts nothing and is not counted.
        func stars(_ count: Int) -> String { " " + Array(repeating: "*", count: count).joined(separator: " ") }
        let failure = try #require(Self.failure(Self.scenario(vars: "vars:\n  A: \"\(stars(ScenarioLimits.asterisks + 1))\"\n")))
        #expect(failure.diagnostics.map(\.position) == [ScenarioSourcePosition(line: 4, column: 8 + 2 * ScenarioLimits.asterisks)])
        #expect(failure.diagnostics.first?.message.contains("\(ScenarioLimits.asterisks)") == true)
        #expect(failure.diagnostics.map(\.limit) == [.init(.aliases, maximum: ScenarioLimits.asterisks)])
        #expect(Self.failure(Self.scenario(vars: "vars:\n  A: \"\(stars(ScenarioLimits.asterisks))\"\n")) == nil)
        // Inside a word an asterisk starts nothing, however many there are.
        let words = String(repeating: "*b", count: 500)
        #expect(Self.failure(Self.scenario(vars: "vars:\n  A: \"a\(words)\"\n")) == nil)
    }

    /// A tree that holds one node many times over, as Yams builds it for an alias: `levels` levels,
    /// each a sequence of the level below twice, so a walk visits 2^levels nodes.
    static func sharedTree(levels: Int) -> Node {
        var node = Node.scalar(.init("x"))
        for _ in 0..<levels { node = .sequence(.init([node, node])) }
        return node
    }

    /// The same, with mappings: each level is a mapping of two keys that hold the level below.
    static func sharedMappings(levels: Int) -> Node {
        var node = Node.scalar(.init("x"))
        for _ in 0..<levels { node = .mapping(.init([("a", node), ("b", node)])) }
        return node
    }

    @Test("Every walk over the tree stops at the node budget, even for a tree the text scan never saw",
          .timeLimit(.minutes(1)))
    func nodeBudget() throws {
        let root = Self.sharedTree(levels: 22)
        var structure = ScenarioNodeReader(lines: [])
        structure.checkStructure(root, path: "")
        #expect(structure.diagnostics.map(\.code) == [.tooLarge])
        #expect(structure.diagnostics.map(\.limit) == [.init(.nodes, maximum: ScenarioLimits.nodeVisits)])
        #expect(structure.diagnostics.first?.message.contains("\(ScenarioLimits.nodeVisits)") == true)

        var scalars = ScenarioNodeReader(lines: [])
        _ = scalars.scalars(root)
        #expect(scalars.diagnostics.map(\.code) == [.tooLarge])

        var values = ScenarioNodeReader(lines: [])
        _ = values.value(root)
        #expect(values.diagnostics.map(\.code) == [.tooLarge])

        var references = ScenarioNodeReader(lines: [])
        references.checkNoElementReferences(Self.sharedMappings(levels: 22), path: "")
        #expect(references.diagnostics.map(\.code) == [.tooLarge])
    }

    @Test("A tree within the budget is walked in full")
    func nodeBudgetLeavesRealFilesAlone() throws {
        var reader = ScenarioNodeReader(lines: [])
        reader.checkStructure(Self.sharedTree(levels: 10), path: "")
        #expect(reader.diagnostics.isEmpty)
    }

    @Test("A very deep flow nesting is refused with a position, without overflowing the stack")
    func deepFlowNesting() throws {
        let deep = String(repeating: "[", count: 100_000)
        let failure = try #require(Self.failure(Self.scenario(steps: "  - tap: { query: \(deep) }")))
        #expect(failure.diagnostics.count == 1)
        #expect(failure.diagnostics[0].message.contains("\(ScenarioLimits.depth)"))
        #expect(failure.diagnostics[0].code == .tooLarge)
        #expect(failure.diagnostics[0].limit == .init(.nesting, maximum: ScenarioLimits.depth))
        #expect(failure.diagnostics[0].position.line == 4)
    }

    @Test("A very deep block nesting is refused with a position")
    func deepBlockNesting() throws {
        var lines = ["name: S", "app: a.b", "steps:"]
        for level in 0..<500 { lines.append(String(repeating: " ", count: level * 2) + "- ") }
        let failure = try #require(Self.failure(lines.joined(separator: "\n")))
        #expect(failure.diagnostics.contains { $0.message.contains("deeper than \(ScenarioLimits.depth)") })
        #expect(failure.diagnostics.contains { $0.limit == .init(.nesting, maximum: ScenarioLimits.depth) })
    }

    @Test("A file over the size limit is refused at 1:1 without being parsed")
    func oversizedFile() throws {
        let source = Self.scenario(steps: "  - tap: { query: " + String(repeating: "a", count: ScenarioLimits.sourceBytes) + " }")
        let failure = try #require(Self.failure(source))
        #expect(failure.diagnostics.map(\.position) == [ScenarioSourcePosition(line: 1, column: 1)])
        #expect(failure.diagnostics[0].message.contains("\(ScenarioLimits.sourceBytes)"))
        #expect(failure.diagnostics[0].code == .tooLarge)
        #expect(failure.diagnostics[0].limit == .init(.fileSize, maximum: ScenarioLimits.sourceBytes))
    }

    @Test("A scalar over the limit is refused at its own position")
    func longScalar() throws {
        let source = Self.scenario(steps: "  - type_text: { text: " + String(repeating: "a", count: ScenarioLimits.scalarBytes + 1) + " }")
        let failure = try #require(Self.failure(source))
        let long = try #require(failure.diagnostics.first { $0.message.contains("\(ScenarioLimits.scalarBytes)") })
        #expect(long.position.line == 4)
        #expect(long.code == .tooLarge)
        #expect(long.limit == .init(.text, maximum: ScenarioLimits.scalarBytes))
    }

    @Test("More steps or variables than the limits are refused at the first one over")
    func countLimits() throws {
        let steps = (0...ScenarioLimits.steps).map { _ in "  - go_home" }.joined(separator: "\n")
        let tooManySteps = try #require(Self.failure(Self.scenario(steps: steps)))
        #expect(tooManySteps.diagnostics.map(\.position) == [ScenarioSourcePosition(line: 4 + ScenarioLimits.steps, column: 5)])
        #expect(tooManySteps.diagnostics.map(\.limit) == [.init(.steps, maximum: ScenarioLimits.steps)])
        let vars = "vars:\n" + (0...ScenarioLimits.variables).map { "  V\($0): x\n" }.joined()
        let tooManyVars = try #require(Self.failure(Self.scenario(vars: vars)))
        #expect(tooManyVars.diagnostics.contains {
            $0.path == "vars" && $0.code == .tooLarge && $0.limit == .init(.variables, maximum: ScenarioLimits.variables)
        })
    }

    @Test("Only a file over a limit is tooLarge, and every tooLarge names its limit")
    func limitOnlyOnTooLarge() throws {
        let failure = try #require(Self.failure(Self.scenario(steps: "  - tap: { nope: 1 }")))
        #expect(!failure.diagnostics.isEmpty)
        #expect(failure.diagnostics.allSatisfy { $0.code != .tooLarge && $0.limit == nil })
    }

    @Test("An empty or blank file says so at 1:1")
    func emptyFile() throws {
        for source in ["", "   \n\n", "# only a comment\n"] {
            let failure = try #require(Self.failure(source))
            #expect(failure.diagnostics.map(\.position) == [ScenarioSourcePosition(line: 1, column: 1)])
        }
    }

    @Test("A plain scalar that continues on the next line is text, even when the line starts with * or a quote")
    func plainScalarContinuation() throws {
        let source = """
        name: S
        description: Compare apples
          *and* oranges
          'tis fine
          &also text
        app: a.b
        steps:
          - tap: { query: Save }
        """
        let scenario = try ScenarioParser.parse(source).get()
        #expect(scenario.description == "Compare apples *and* oranges 'tis fine &also text")
    }

    @Test("A stray quote in a continuation line cannot hide an alias that follows")
    func quoteInContinuationDoesNotHideAlias() throws {
        let source = """
        name: S
        description: foo
          'tis
        app: a.b
        vars:
          A: &a x
        steps:
          - go_home
        """
        let failure = try #require(Self.failure(source))
        #expect(failure.diagnostics.first?.position == ScenarioSourcePosition(line: 6, column: 6))
    }

    @Test("A line break escaped in a double-quoted scalar keeps later positions right")
    func escapedLineBreakKeepsPositions() throws {
        let source = "name: \"abc \\\n  def\"\napp: a.b\nvars:\n  A: &a x\nsteps:\n  - go_home\n"
        let failure = try #require(Self.failure(source))
        #expect(failure.diagnostics.first?.position == ScenarioSourcePosition(line: 5, column: 6))
    }

    @Test("An alias cannot hide behind a flow indicator the scan could misread", arguments: [
        "  - tap: { query: a, ? *x : b }",
        #"  - tap: { "query":*x }"#,
        "  - tap: { [a]:*x }",
        "  - tap: [!t,*x]",
        "  - tap: [!<tag:yaml.org,2002:str>,*x]",
    ])
    func aliasBehindFlowIndicators(step: String) throws {
        let failure = try #require(Self.failure(Self.scenario(steps: step)))
        #expect(failure.diagnostics.contains { $0.message.contains("aliases") })
    }

    @Test("A Unicode line separator is refused at its position, since the scan and libyaml would disagree on lines")
    func unicodeLineSeparators() throws {
        for separator in ["\u{85}", "\u{2028}", "\u{2029}"] {
            let source = "name: S # note\(separator)*a\napp: a.b\nsteps:\n  - go_home\n"
            let failure = try #require(Self.failure(source))
            #expect(failure.diagnostics.map(\.position) == [ScenarioSourcePosition(line: 1, column: 15)])
        }
    }
}
