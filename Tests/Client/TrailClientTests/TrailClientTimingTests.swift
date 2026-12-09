import Foundation
import Testing
@testable import TrailClient

@Suite("Client timing")
struct TrailClientTimingTests {
    @Test("A disabled collector records nothing and still runs the work")
    func disabledCollectorRecordsNothing() async throws {
        let timing = TrailClientTiming(format: nil)
        let value = try await timing.measure("ensure") { 3 }
        timing.record("operation", nanoseconds: 5)
        #expect(value == 3)
        #expect(!timing.isEnabled)
        #expect(timing.phases().isEmpty)
        #expect(timing.renderedReport() == nil)
    }

    @Test("A phase that runs twice is one row with a count, in first-run order")
    func repeatedPhaseIsOneRow() {
        let timing = TrailClientTiming(format: .table)
        timing.record("ensure", nanoseconds: 2_000_000)
        timing.record("operation", nanoseconds: 10_000_000)
        timing.record("ensure", nanoseconds: 3_000_000)

        let phases = timing.phases()
        #expect(phases.map(\.name) == ["ensure", "operation"])
        #expect(phases[0].count == 2)
        #expect(phases[0].totalNanoseconds == 5_000_000)
        #expect(phases[0].maximumNanoseconds == 3_000_000)
    }

    @Test("A phase that throws is still timed and the error reaches the caller")
    func throwingPhaseIsTimed() async {
        struct Refused: Error {}
        let timing = TrailClientTiming(format: .json)
        await #expect(throws: Refused.self) {
            try await timing.measure("operation") { throw Refused() }
        }
        #expect(timing.phases().map(\.name) == ["operation"])
    }

    @Test("Turning the collector on later starts recording from there")
    func enableStartsRecording() {
        let timing = TrailClientTiming(format: nil)
        timing.record("before", nanoseconds: 1)
        timing.enable(.json)
        timing.record("after", nanoseconds: 1)
        #expect(timing.phases().map(\.name) == ["after"])
        #expect(timing.format == .json)
    }

    @Test("The JSON report is one line a harness can decode")
    func jsonReportDecodes() throws {
        let timing = TrailClientTiming(format: .json)
        timing.record("ensure", nanoseconds: 4_200_000)
        let rendered = try #require(timing.renderedReport())
        #expect(!rendered.contains("\n"))
        let report = try JSONDecoder().decode(
            TrailClientTiming.Report.self,
            from: Data(rendered.utf8)
        )
        #expect(report.timing.phases.first?.name == "ensure")
        #expect(report.timing.phases.first?.totalNanoseconds == 4_200_000)
    }

    @Test("The table shows milliseconds and marks a repeated phase")
    func tableReport() {
        let report = TrailClientTiming.Report(
            timing: .init(
                processStartToMainNanoseconds: 12_300_000,
                processTotalNanoseconds: 80_000_000,
                phases: [
                    .init(name: "ensure", count: 2, totalNanoseconds: 9_500_000, maximumNanoseconds: 6_000_000),
                    .init(name: "operation", count: 1, totalNanoseconds: 41_250_000, maximumNanoseconds: 41_250_000),
                ]
            )
        )
        let lines = TrailClientTiming.table(report).split(separator: "\n").map(String.init)
        #expect(lines.count == 4)
        #expect(lines[0].hasPrefix("process start → main"))
        #expect(lines[0].hasSuffix("12.3 ms"))
        #expect(lines[1].hasSuffix("9.5 ms  ×2"))
        #expect(lines[2].hasSuffix("41.2 ms") || lines[2].hasSuffix("41.3 ms"))
        #expect(lines[3].hasSuffix("80.0 ms"))
    }

    @Test(
        "TRAIL_TIMING values",
        arguments: [
            ("1", TrailClientTiming.Format.table), ("true", .table), ("table", .table),
            ("json", .json), ("JSON", .json),
        ] as [(String, TrailClientTiming.Format)]
    )
    func formatNames(value: String, expected: TrailClientTiming.Format) {
        #expect(TrailClientTiming.format(named: value) == expected)
    }

    @Test("Anything else leaves timing off")
    func unknownFormatIsOff() {
        #expect(TrailClientTiming.format(named: "0") == nil)
        #expect(TrailClientTiming.format(named: "") == nil)
        #expect(TrailClientTiming.format(named: "yes") == nil)
    }

    #if canImport(Darwin)
    @Test("The host can tell how long this process has been alive")
    func processAgeIsKnown() throws {
        let age = try #require(TrailClientTiming.nanosecondsSinceProcessStart())
        #expect(age > 0)
    }
    #endif
}
