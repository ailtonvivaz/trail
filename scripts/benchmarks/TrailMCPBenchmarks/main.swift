import Foundation

@_spi(Benchmark) import TrailMCP

@main
struct TrailMCPBenchmarks {
    static func main() async throws {
        let iterations = try parseIterations(
            Array(CommandLine.arguments.dropFirst())
        )
        let report = try await TrailMCPBenchmarkHarness.run(iterations: iterations)
        FileHandle.standardOutput.write(report)
        FileHandle.standardOutput.write(Data("\n".utf8))
    }
}

private func parseIterations(_ arguments: [String]) throws -> Int {
    if arguments.isEmpty {
        return 100
    }
    guard arguments.count == 2,
          arguments[0] == "--iterations",
          let value = Int(arguments[1]),
          value >= TrailMCPBenchmarkHarness.minimumIterations,
          value <= TrailMCPBenchmarkHarness.maximumIterations
    else {
        throw BenchmarkCLIError.invalidArguments
    }
    return value
}

private enum BenchmarkCLIError: Error, LocalizedError {
    case invalidArguments

    var errorDescription: String? {
        "Usage: trail-mcp-benchmark [--iterations 10...10000]"
    }
}
