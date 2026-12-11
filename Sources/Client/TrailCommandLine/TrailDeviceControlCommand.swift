import ArgumentParser
import Foundation
import TrailClient

/// Reads or releases exclusive single-agent control on a device.
struct DeviceControlCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "control",
        abstract: "Show or release exclusive agent control of a device.",
        discussion: """
            At most one agent (CLI or MCP client) controls a device at a time. `get` shows which \
            agent currently holds control, or that the device is free. `release` clears an active \
            agent's control reservation immediately (the CLI twin of Take Over in Trail Desktop \
            and Trail Remote) without locking the device for humans.
            """,
        subcommands: [DeviceControlGetCommand.self, DeviceControlReleaseCommand.self],
        defaultSubcommand: DeviceControlGetCommand.self
    )
}

struct DeviceControlGetCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "get",
        abstract: "Show which agent currently holds exclusive control of the device. Read-only."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let device = self.device
        let json = self.json
        try await runCommand(command: "devices.control.get", json: json) { environment, output in
            let resolved = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            ).deviceID
            let state = try await environment.deviceControl(resolved)
            let human = if let controller = state.controller {
                "\(state.deviceID) is controlled by \(deviceControlLabel(controller))."
            } else {
                "\(state.deviceID) is free."
            }
            try output.success(
                command: "devices.control.get",
                payload: state,
                json: json,
                human: human
            )
        }
    }
}

struct DeviceControlReleaseCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "release",
        abstract: "Release the active agent's exclusive control reservation on the device.",
        discussion: "Immediately clears the controlling agent's reservation and restores free control. Needs --confirm when releasing another client's active reservation."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    @OptionGroup var confirmation: TrailConfirmationOptions

    mutating func run() async throws {
        let device = self.device
        let json = self.json
        let confirmed = confirmation.confirm
        try await runCommand(command: "devices.control.release", json: json) { environment, output in
            let resolved = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            ).deviceID
            if !confirmed {
                let current = try await environment.deviceControl(resolved)
                if let controller = current.controller {
                    let holder = deviceControlLabel(controller)
                    throw TrailClientError(
                        code: .confirmationRequired,
                        message: "Releasing device control held by \(holder) needs your confirmation.",
                        details: [
                            .init(key: "effect", value: "device_control_release"),
                            .init(
                                key: "summary",
                                value: "Releasing control on \(current.deviceID) clears \(holder)'s exclusive reservation immediately."
                            ),
                        ]
                    )
                }
            }
            let receipt = try await environment.releaseDeviceControl(resolved)
            let human = if receipt.released, let previous = receipt.previousController {
                "Released control of \(receipt.deviceID) from \(deviceControlLabel(previous))."
            } else {
                "\(receipt.deviceID) was already free."
            }
            try output.success(
                command: "devices.control.release",
                payload: receipt,
                json: json,
                human: human
            )
        }
    }
}

private func deviceControlLabel(_ driver: DeviceDriver) -> String {
    let client = driver.client
    let label = client.name.map { "\"\(terminalSafeLogText($0))\"" } ?? client.instanceID
    let detail = driver.active ? client.kind.rawValue : "\(client.kind.rawValue), idle"
    return "\(label) (\(detail))"
}
