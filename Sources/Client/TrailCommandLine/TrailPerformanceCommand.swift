import ArgumentParser
import Foundation
import TrailClient

struct PerformanceCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "performance",
        abstract: "Inspect lightweight process performance.",
        subcommands: [PerformanceSampleCommand.self]
    )
}

struct PerformanceSampleCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sample",
        abstract: "Capture one CPU and resident-memory sample."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Option(name: .long, help: "Bundle identifier to resolve when no PID is supplied.")
    var app: String?

    @Option(name: .long, help: "Positive process ID. Overrides app and foreground targeting.")
    var pid: Int?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runCommand(command: "performance.sample", json: json) { environment, output in
            guard pid.map({ $0 > 0 }) ?? true else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "A performance process ID must be positive.",
                    details: [.init(key: "field", value: "pid")]
                )
            }
            let selected = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            )
            let sample = try await environment.samplePerformance(selected.deviceID, app, pid)
            try output.success(
                command: "performance.sample",
                payload: sample,
                json: json,
                human: performanceDescription(sample)
            )
        }
    }
}

private func performanceDescription(_ sample: PerformanceSample) -> String {
    let cpu = sample.metrics.cpuPercent.map { String(format: "%.1f%%", $0) } ?? "unavailable"
    let memory = sample.metrics.residentMemoryBytes.map {
        String(format: "%.1f MiB (%llu bytes)", Double($0) / 1_048_576, $0)
    } ?? "unavailable"
    let target = sample.selectedProcessID.map(String.init) ?? "unresolved"
    var lines = [
        "Target: \(target) (\(sample.targetSource.rawValue))",
        "Application: \(sample.applicationID ?? "-")",
        "CPU: \(cpu)",
        "Resident memory: \(memory)",
        "Captured at: \(sample.capturedAt.ISO8601Format())",
    ]
    if let note = sample.note { lines.append("Note: \(note)") }
    return lines.joined(separator: "\n")
}

