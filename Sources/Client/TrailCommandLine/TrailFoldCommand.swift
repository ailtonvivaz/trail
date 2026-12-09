import ArgumentParser
import TrailClient

struct FoldCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "fold",
        abstract: "Read or move the hinge of a foldable device (iPhone Duo, Pixel Fold).",
        discussion: "Headless: the hinge is driven from the host through the device's own controls, never through Device Hub or Simulator UI. A posture change lights another panel, so it is a geometry change: snapshots and element references taken before it are stale.",
        subcommands: [FoldStatusCommand.self, FoldSetCommand.self],
        defaultSubcommand: FoldStatusCommand.self
    )
}

struct FoldStatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show the posture of the lit panel, the hinge angle, the pose and the poses the device can hold."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let explicitDevice = device
        let json = json
        try await runCommand(command: "fold.status", json: json) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: explicitDevice,
                environment: environment,
                output: output
            )
            let result = try await environment.deviceFold(selected.deviceID)
            try output.success(
                command: "fold.status",
                payload: result,
                json: json,
                human: "Fold for \(result.deviceID)\n" + foldStateText(result.state)
            )
        }
    }
}

struct FoldSetCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Fold to a posture, a named pose or a hinge angle, optionally held in an orientation.",
        discussion: """
        Exactly one target: a posture (folded 0°, unfolded 180°), --pose or --angle. A pose is the \
        shape of the fold, apart from how the device is held: closed (0°, cover), tent (50°, cover), \
        laptop (110°, inner), book (130°, inner) and open (180°, inner). tent and laptop are put \
        down on their side and turn the device landscapeLeft; every other target leaves the device \
        held as it is. --orientation holds it that way instead (open held landscapeLeft shows the \
        iPhone Duo's inner panel tall). A posture or pose waits until the device lights its panel \
        and fails with a timeout otherwise; a tent from an open fold closes first, because the \
        device keeps the inner panel lit coming down. An angle only moves the hinge; the device \
        decides which panel it lights (with hysteresis).
        """
    )

    @Argument(help: "Target posture: folded or unfolded.")
    var posture: DevicePosture?

    @Option(name: .long, help: "Named pose instead of a posture: closed, tent, laptop, book or open.")
    var pose: DevicePose?

    @Option(name: .long, help: "Hinge angle in degrees, 0...180, instead of a posture.")
    var angle: Double?

    @Option(name: .long, help: "Hold the device this way: portrait, portraitUpsideDown, landscapeLeft or landscapeRight.")
    var orientation: HoldOrientation?

    @Option(name: .long, help: "Sweep duration in milliseconds, 0...5000. (default: 1500)")
    var sweepMs: Int?

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let explicitDevice = device
        let json = json
        let posture = posture
        let pose = pose
        let angle = angle
        let orientation = orientation?.physical
        let sweep = sweepMs
        try await runCommand(command: "fold.set", json: json) { environment, output in
            let target = try Self.target(posture: posture, pose: pose, angle: angle)
            let selected = try await selectDevice(
                explicitDeviceID: explicitDevice,
                environment: environment,
                output: output
            )
            let stage = pose.map { "Moving to the \($0.rawValue) pose…" } ?? "Moving the hinge…"
            let result = try await withTrailProgress(
                environment: environment,
                json: json,
                stage: stage
            ) {
                try await environment.changeDeviceFold(selected.deviceID, target, orientation, sweep)
            }
            let headline = pose.map { "Pose \($0.rawValue) for \(result.deviceID)" }
                ?? "Fold changed for \(result.deviceID)"
            try output.success(
                command: "fold.set",
                payload: result,
                json: json,
                human: "\(headline) in \(result.durationMilliseconds) ms\n"
                    + "Before:\n" + foldStateText(result.before) + "\n"
                    + "After:\n" + foldStateText(result.after)
            )
        }
    }

    /// Exactly one of a posture, a pose or an angle, as the API takes it.
    static func target(posture: DevicePosture?, pose: DevicePose?, angle: Double?) throws -> DeviceFoldTarget {
        switch (posture, pose, angle) {
        case let (posture?, nil, nil): return .posture(posture)
        case let (nil, pose?, nil): return .pose(pose)
        case let (nil, nil, angle?): return .angle(angle)
        default:
            throw TrailClientError(
                code: .invalidArgument,
                message: "Pass exactly one of a posture (folded|unfolded), --pose or --angle."
            )
        }
    }
}

/// The orientations a device can be held in (a fold change or a turn).
enum HoldOrientation: String, ExpressibleByArgument, CaseIterable {
    case portrait
    case portraitUpsideDown
    case landscapeLeft
    case landscapeRight

    var physical: DevicePhysicalOrientation {
        switch self {
        case .portrait: .portrait
        case .portraitUpsideDown: .portraitUpsideDown
        case .landscapeLeft: .landscapeLeft
        case .landscapeRight: .landscapeRight
        }
    }
}

extension DevicePosture: ExpressibleByArgument {}
extension DevicePose: ExpressibleByArgument {}

func foldStateText(_ state: DeviceFoldState) -> String {
    var lines = ["Posture: \(state.posture.rawValue)"]
    if let angle = state.hingeAngleDegrees {
        lines.append("Hinge: \(String(format: "%.1f", angle))°")
    } else {
        lines.append("Hinge: no reading")
    }
    lines.append("Orientation: \(state.orientation?.rawValue ?? "unknown")")
    lines.append("Pose: \(state.pose?.rawValue ?? "none")")
    lines.append("Poses: \(state.supportedPoses.map(\.rawValue).joined(separator: ", "))")
    lines.append("Display: \(state.displayIdentifier) (\(state.panelCount) panels)")
    return lines.joined(separator: "\n")
}

struct RotateCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rotate",
        abstract: "Hold the device in a physical orientation (any device: Simulator, Emulator or physical iPhone/Android, foldable or not).",
        discussion: "Headless, as Device Hub's orientation picker: the guest redraws for the turn, and an app that keeps one orientation stays as it is. On a physical iPhone the device turns as if held so (the UI follows unless the user's rotation lock is on). The screen geometry reports the turn a moment later, so snapshots and element references taken before it are stale."
    )

    @Argument(help: "Orientation: portrait, portraitUpsideDown, landscapeLeft (top turned left) or landscapeRight.")
    var orientation: HoldOrientation

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let explicitDevice = device
        let json = json
        let orientation = orientation.physical
        try await runCommand(command: "device.rotate", json: json) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: explicitDevice,
                environment: environment,
                output: output
            )
            let result = try await environment.changeDeviceOrientation(selected.deviceID, orientation)
            try output.success(
                command: "device.rotate",
                payload: result,
                json: json,
                human: "Held \(result.deviceID) \(result.orientation.rawValue) in \(result.durationMilliseconds) ms"
            )
        }
    }
}
