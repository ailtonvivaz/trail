import ArgumentParser
import TrailClient

struct ToolsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "tools",
        abstract: "List Tool capabilities available for one device."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runCommand(command: "tools", json: json) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            )
            let report = try await environment.toolCapabilities(selected.deviceID)
            output.diagnostics(report.capabilities.compactMap(\.diagnostic))
            let human = report.capabilities
                .sorted { lhs, rhs in lhs.capabilityID.rawValue < rhs.capabilityID.rawValue }
                .map { capability in
                let operations = capability.operations.isEmpty
                    ? "no operations"
                    : capability.operations
                        .sorted { lhs, rhs in lhs.operationID < rhs.operationID }
                        .map { operation in
                            "\(operation.operationID)=\(operation.status.rawValue)"
                        }
                        .joined(separator: ",")
                return "\(capability.capabilityID.rawValue)\t\(capability.status.rawValue)\t\(operations)"
            }.joined(separator: "\n")
            try output.success(
                command: "tools",
                payload: report,
                json: json,
                human: human.isEmpty ? "No Tool capabilities reported." : human
            )
        }
    }
}
