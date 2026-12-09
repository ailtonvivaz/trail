import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("trail --timing")
struct TrailTimingFlagTests {
    @Test("The flag is taken off the line before the parser sees it, wherever it sits")
    func flagIsRemoved() {
        let parsed = TrailCLIMain.timingArguments(from: ["tap", "--timing", "--at", "0.5,0.5"])
        #expect(parsed.timing == .table)
        #expect(parsed.remaining == ["tap", "--at", "0.5,0.5"])
    }

    @Test("--timing=json asks for the one-line report")
    func jsonFormat() {
        let parsed = TrailCLIMain.timingArguments(from: ["--timing=json", "sessions"])
        #expect(parsed.timing == .json)
        #expect(parsed.remaining == ["sessions"])
    }

    @Test("Without the flag the line is untouched")
    func noFlag() {
        let parsed = TrailCLIMain.timingArguments(from: ["devices", "--json"])
        #expect(parsed.timing == nil)
        #expect(parsed.remaining == ["devices", "--json"])
    }

    @Test("An unknown format is left for the parser to reject")
    func unknownFormatIsKept() {
        let parsed = TrailCLIMain.timingArguments(from: ["--timing=xml", "devices"])
        #expect(parsed.timing == nil)
        #expect(parsed.remaining == ["--timing=xml", "devices"])
    }

    @Test("After `--` the text belongs to the command, even if it reads --timing")
    func afterTerminatorIsText() {
        let parsed = TrailCLIMain.timingArguments(from: ["type", "--", "--timing"])
        #expect(parsed.timing == nil)
        #expect(parsed.remaining == ["type", "--", "--timing"])
    }
}
