import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("Trail CLI error details")
struct TrailCommandErrorDetailsTests {
    @Test("evidence keys print one compact line each, in producer order")
    func printsEvidence() {
        let lines = TrailCommandErrorDetails.lines(for: [
            .init(key: "reason", value: "stale"),
            .init(key: "candidateCount", value: "2"),
        ])
        #expect(lines == ["  reason: stale", "  candidateCount: 2"])
    }

    @Test("keys that can carry typed text or selectors are never printed")
    func hidesSensitiveKeys() {
        let details = [
            "selector", "value", "expectedText", "observedText", "snapshotValue", "character",
            "credential", "pin", "typedText", "searchQuery", "authToken", "stderr", "header",
        ].map { TrailErrorDetail(key: $0, value: "SECRET") }
        #expect(TrailCommandErrorDetails.lines(for: details).isEmpty)
    }

    @Test("multi-line and long values collapse to one bounded line")
    func compactsValues() {
        let lines = TrailCommandErrorDetails.lines(for: [
            .init(key: "cause", value: "first\n  second\n\nthird"),
            .init(key: "reason", value: String(repeating: "x", count: 500)),
            .init(key: "empty", value: "  "),
        ])
        #expect(lines[0] == "  cause: first second third")
        #expect(lines[1].count < 230 && lines[1].hasSuffix("…"))
        #expect(lines.count == 2)
    }
}
