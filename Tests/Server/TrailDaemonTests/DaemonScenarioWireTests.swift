import Foundation
import Testing
import TrailClient
@testable import TrailDaemon
import TrailWorkspace

struct DaemonScenarioWireTests {
    @Test("A file over a limit reaches the client as tooLarge with the limit it crosses")
    func scenarioLimitOnTheWire() throws {
        let source = "name: S\napp: a.b\nsteps:\n  - tap: { query: " + String(repeating: "[", count: 100) + " }\n"
        guard case let .failure(failure) = ScenarioParser.parse(source) else {
            Issue.record("a nesting over the limit parsed")
            return
        }
        let wire = DaemonScenarioWire.diagnostics(failure)
        let decoded = try JSONDecoder().decode([TrailScenarioDiagnostic].self, from: JSONEncoder().encode(wire))
        #expect(decoded.map(\.code) == ["tooLarge"])
        #expect(decoded.map(\.limit?.kind) == ["nesting"])
        #expect(decoded.map(\.limit?.maximum) == [ScenarioLimits.depth])
    }
}
