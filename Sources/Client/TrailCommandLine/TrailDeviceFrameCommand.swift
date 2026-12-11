import ArgumentParser
import TrailHost
import TrailClient
import TrailInstallation

/// `trail devices frame`: why a device has, or lacks, its physical frame, and the repair.
struct DeviceFrameCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "frame",
        abstract: "Explain and repair a device's missing physical frame.",
        discussion: """
            An Android Virtual Device created with `avdmanager create avd` has no skin lines in its \
            config.ini. Trail still shows its frame, from the SDK's skin for the AVD's hardware \
            profile, without writing anything; the Emulator's own window has none. `diagnose` says \
            which case applies; `repair` shows the lines that give the Emulator its frame too and, \
            with --apply, writes them after a backup of config.ini beside it.
            """,
        subcommands: [DeviceFrameDiagnoseCommand.self, DeviceFrameRepairCommand.self],
        defaultSubcommand: DeviceFrameDiagnoseCommand.self
    )
}

struct DeviceFrameDiagnoseCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "diagnose",
        abstract: "Say why the device has, or lacks, its physical frame. Read-only."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let explicitDevice = device
        let json = json
        try await runCommand(command: "device.frame.diagnose", json: json) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: explicitDevice,
                environment: environment,
                output: output
            )
            let report = try await environment.diagnoseDeviceFrame(selected.deviceID)
            try output.success(
                command: "device.frame.diagnose",
                payload: report,
                json: json,
                human: shellFrameDiagnosisLines(report.diagnosis).joined(separator: "\n")
            )
        }
    }
}

struct DeviceFrameRepairCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "repair",
        abstract: "Show, or with --apply write, the lines that give the Emulator's window its frame.",
        discussion: """
            Without --apply nothing is written: the plan is printed. With --apply the AVD's \
            config.ini is copied beside itself (config.ini.trail-backup-<time>) and its skin lines \
            are written; the Emulator's own window shows the frame on its next boot.
            """
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Write the lines (after a backup). Without it, only print the plan.")
    var apply = false

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let explicitDevice = device
        let apply = apply
        let json = json
        try await runCommand(command: "device.frame.repair", json: json) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: explicitDevice,
                environment: environment,
                output: output
            )
            let report = try await environment.repairDeviceFrame(selected.deviceID, apply)
            try output.success(
                command: "device.frame.repair",
                payload: report,
                json: json,
                human: shellFrameRepairLines(report, applyRequested: apply).joined(separator: "\n")
            )
        }
    }
}

/// One Doctor line per device whose configuration lacks its frame, under its platform's line.
func shellFrameAdvisoryLine(_ diagnosis: DeviceShellFrameDiagnosis) -> String {
    let state = shellFrameStateText(diagnosis.state)
    guard diagnosis.trailShowsFrame else {
        return "  \(diagnosis.deviceID): no frame (\(state)); \(shellFrameUnrepairableText(diagnosis))"
    }
    let shows = diagnosis.repair?.artSource == nil
        ? "Trail shows its frame"
        : "Trail shows its frame once Android Studio's art is downloaded"
    return "  \(diagnosis.deviceID): \(shows); the Emulator's window has none (\(state)); "
        + "repair: trail devices frame repair --device \(diagnosis.deviceID) --apply"
}

func shellFrameDiagnosisLines(_ diagnosis: DeviceShellFrameDiagnosis) -> [String] {
    switch diagnosis.state {
    case .available: return ["\(diagnosis.deviceID): frame available."]
    case .frameDisabled:
        return ["\(diagnosis.deviceID): frame turned off in the AVD's settings (skin.path=\(diagnosis.declaredSkinPath ?? "")); Trail leaves it off."]
    default: break
    }
    let state = shellFrameStateText(diagnosis.state)
    guard let plan = diagnosis.repair else {
        return [
            "\(diagnosis.deviceID): no frame — \(state).",
            "Not repairable here: \(shellFrameUnrepairableText(diagnosis)).",
        ]
    }
    let repair = "`trail devices frame repair --device \(diagnosis.deviceID) --apply`"
    guard let source = plan.artSource else {
        return [
            "\(diagnosis.deviceID): Trail shows the frame from \(plan.skinPath); the Emulator's own window has none — \(state).",
            "To give the Emulator its frame too, \(repair) writes to \(plan.configPath):",
        ] + plan.lines.map { "  \($0)" }
    }
    return [
        "\(diagnosis.deviceID): Trail shows the frame once Android Studio's art is downloaded (on demand, from \(source)); the Emulator's own window has none — \(state).",
        "To give the Emulator its frame too, \(repair) copies that art to \(plan.skinPath) and writes to \(plan.configPath):",
    ] + plan.lines.map { "  \($0)" }
}

func shellFrameRepairLines(_ report: DeviceShellFrameRepairReport, applyRequested: Bool) -> [String] {
    let diagnosis = report.diagnosis
    if report.applied {
        return [
            "Repaired \(diagnosis.deviceID): the Emulator's window shows the frame on its next boot.",
            "Backup of the previous config.ini: \(report.backupPath ?? "")",
        ]
    }
    if !diagnosis.needsAttention {
        return shellFrameDiagnosisLines(diagnosis) + ["Nothing written."]
    }
    guard diagnosis.repair != nil, !applyRequested else {
        return shellFrameDiagnosisLines(diagnosis)
    }
    return shellFrameDiagnosisLines(diagnosis) + ["Nothing written. Run again with --apply to write it."]
}

private func shellFrameStateText(_ state: DeviceShellFrameState) -> String {
    switch state {
    case .available: "frame available"
    case .frameDisabled: "frame turned off in the AVD's settings"
    case .skinNotDeclared: "config.ini declares no skin"
    case .skinPathMissing: "the declared skin is not on \(TrailHostWording.thisHost)"
    case .noHardwareProfile: "config.ini has no hardware profile (hw.device.name)"
    case .configUnreadable: "config.ini could not be read"
    }
}

private func shellFrameUnrepairableText(_ diagnosis: DeviceShellFrameDiagnosis) -> String {
    switch diagnosis.unrepairableReason {
    case .skinNotOnThisMac:
        "no skin artwork for \(diagnosis.hardwareModel ?? "this device"), neither on \(TrailHostWording.thisHost) nor in Android Studio's public art"
    case .noHardwareProfile: "no hardware profile to pick a skin by"
    case .configUnreadable: "config.ini could not be read"
    case nil: "no repair"
    }
}
