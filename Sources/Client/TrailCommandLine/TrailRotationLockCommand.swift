import ArgumentParser
import TrailClient

struct RotationCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rotation",
        abstract: "Read or change a physical Android device's own auto-rotate setting.",
        discussion: "The setting belongs to the device: the user, an app or another tool may have changed it. Turning a device with `trail rotate` locks its rotation, because the device would turn the interface back to its sensor within a moment; Trail gives the user's own setting back when the Session ends. `auto` hands the rotation back to the sensor now and settles that restoration; `lock` holds the interface at the rotation it has. Simulators, emulators and iPhones have no such setting: they fail capability_unavailable.",
        subcommands: [RotationStatusCommand.self, RotationAutoCommand.self, RotationLockCommand.self],
        defaultSubcommand: RotationStatusCommand.self
    )
}

struct RotationStatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show whether the device rotates automatically, who locked it and at which turn."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let explicitDevice = device
        let json = json
        try await runCommand(command: "rotation.status", json: json) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: explicitDevice,
                environment: environment,
                output: output
            )
            let result = try await environment.deviceRotationLock(selected.deviceID)
            try output.success(
                command: "rotation.status",
                payload: result,
                json: json,
                human: "Rotation of \(result.deviceID)\n" + rotationLockText(result.state)
            )
        }
    }
}

struct RotationAutoCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "auto",
        abstract: "Turn auto-rotate on: the sensor decides the rotation again.",
        discussion: "If Trail had locked the rotation, this settles the restoration it owed: the device stays automatic when the Session ends."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await RotationLockChange.run(automatic: true, device: device, json: json)
    }
}

struct RotationLockCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "lock",
        abstract: "Turn auto-rotate off: hold the interface at the rotation it has now.",
        discussion: "Trail saves the user's own setting first and gives it back when the Session ends (or on `trail rotation auto`). A device already locked is left as it is."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await RotationLockChange.run(automatic: false, device: device, json: json)
    }
}

private enum RotationLockChange {
    static func run(automatic: Bool, device: String?, json: Bool) async throws {
        let command = automatic ? "rotation.auto" : "rotation.lock"
        try await runCommand(command: command, json: json) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            )
            let result = try await environment.setDeviceRotationLock(selected.deviceID, automatic)
            let headline = automatic ? "Auto-rotate on for" : "Auto-rotate off for"
            try output.success(
                command: command,
                payload: result,
                json: json,
                human: "\(headline) \(result.deviceID)\n" + rotationLockText(result.state)
            )
        }
    }
}

/// Says the setting and who holds it: Trail's lock is undone with the Session (or `trail rotation
/// auto`); a lock the device already had is its user's.
func rotationLockText(_ state: DeviceRotationLockState) -> String {
    guard !state.automatic else { return "Auto-rotate: on (the sensor decides)" }
    let turns = state.lockedTurns.map { "\($0) quarter turn\($0 == 1 ? "" : "s")" } ?? "unknown turn"
    let who = state.changedByTrail
        ? "locked by Trail, restored when the Session ends or with `trail rotation auto`"
        : "locked on the device (not by Trail)"
    return "Auto-rotate: off, held at \(turns); \(who)"
}
