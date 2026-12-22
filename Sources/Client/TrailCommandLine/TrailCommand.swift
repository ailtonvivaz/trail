import Foundation
import ArgumentParser
import TrailClient
import TrailInstallation

struct TrailCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "trail",
        abstract: "Inspect and control Trail device sessions.",
        version: "\(TrailProduct.commandName) \(TrailProductVersion.current) (protocol \(TrailProtocolVersion.current), build \(TrailBuildIdentity.current ?? "unknown"))",
        subcommands: [
            DaemonCommand.self,
            DoctorCommand.self,
            DevicesCommand.self,
            ToolsCommand.self,
            ApplicationCommand.self,
            LogsCommand.self,
            AppDataCommand.self,
            PerformanceCommand.self,
            AccessibilityCommand.self,
            LocationCommand.self,
            PermissionsCommand.self,
            BiometricsCommand.self,
            ClipboardCommand.self,
            ScreenReaderCommandGroup.self,
            RegionalCommand.self,
            NetworkCommand.self,
            ReactNativeCommand.self,
            CameraCommand.self,
            MicrophoneCommand.self,
            SoundCommand.self,
            ScreenCommand.self,
            StreamCommand.self,
            SnapshotCommand.self,
            ScrollCommand.self,
            WaitCommand.self,
            InputTapCommand.self,
            InputDoubleTapCommand.self,
            InputLongPressCommand.self,
            InputSwipeCommand.self,
            InputDragCommand.self,
            InputPinchCommand.self,
            InputTypeCommand.self,
            InputFillCommand.self,
            InputClearCommand.self,
            InputKeyCommand.self,
            InputButtonCommand.self,
            InputHomeCommand.self,
            InputBackCommand.self,
            InputAppSwitcherCommand.self,
            InputShakeCommand.self,
            ScenarioCommand.self,
            BatchCommand.self,
            AssertCommand.self,
            MCPCommand.self,
            SessionsCommand.self,
            SessionCommand.self,
            SimulatorCommand.self,
            RemoteCommand.self,
            NetworkSharingCommand.self,
            FoldCommand.self,
            RotateCommand.self,
            RotationCommand.self,
            CaptureCommand.self,
            GuideCommand.self,
            IntegrationsCommand.self,
            CLICommand.self,
            CrashCommand.self,
            DiagnosticsCommand.self,
            QuitSettingsCommand.self,
            UpdateCommand.self,
            SetupCommand.self,
            ObserveCommand.self,
        ]
    )

    static func execute(
        arguments: [String],
        environment: TrailCommandEnvironment
    ) async throws {
        try await TrailCommandContext.$environment.withValue(environment) {
            var command = try await asyncParseAsRoot(arguments)
            if var asyncCommand = command as? any AsyncParsableCommand {
                try await asyncCommand.run()
            } else {
                try command.run()
            }
        }
    }

    mutating func run() async throws {
        throw CleanExit.helpRequest(self)
    }
}

struct DaemonCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "daemon",
        abstract: "Manage the local Trail daemon.",
        subcommands: [
            DaemonStartCommand.self, DaemonStatusCommand.self, DaemonHealthCommand.self,
            DaemonStopCommand.self,
        ]
    )
}

struct DaemonStartCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "start")

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runCommand(command: "daemon.start", json: json) { environment, output in
            let daemon = try await withTrailProgress(
                environment: environment,
                json: json,
                stage: "Starting daemon…",
                operation: environment.ensureDaemon
            )
            try output.success(
                command: "daemon.start",
                payload: daemon,
                json: json,
                human: "Trail daemon is running.\n"
                    + "PID: \(daemon.processID)\n"
                    + "URL: \(daemon.baseURL.absoluteString)\n"
                    + "Boot ID: \(daemon.daemonBootID)"
            )
        }
    }
}

struct DaemonStatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status")

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runCommand(command: "daemon.status", json: json) { environment, output in
            let status = await environment.daemonStatus()
            let payload: DaemonStatusOutput
            let human: String
            switch status {
            case .stopped:
                payload = DaemonStatusOutput(state: "stopped", daemon: nil, reason: nil)
                human = "Trail daemon is stopped."
            case let .running(daemon):
                // Only a running daemon is asked; status must never start one.
                var platforms: [String] = []
                var readiness: HostReadinessReport?
                do {
                    let report = try await environment.hostReadiness()
                    readiness = report
                    platforms = hostPlatformLines(report)
                } catch {
                    output.diagnostic(
                        code: "host_readiness_unavailable",
                        message: "Platform readiness could not be read from the running daemon."
                    )
                }
                payload = DaemonStatusOutput(
                    state: "running",
                    daemon: daemon,
                    reason: nil,
                    hostReadiness: readiness
                )
                human = "Trail daemon is running.\n"
                    + "PID: \(daemon.processID)\n"
                    + "URL: \(daemon.baseURL.absoluteString)\n"
                    + "Boot ID: \(daemon.daemonBootID)"
                    + (daemon.productVersion.map { "\nVersion: \($0)" } ?? "")
                    + (daemon.executable.map { "\nExecutable: \($0)" } ?? "")
                    + platforms.map { "\n" + $0 }.joined()
            case let .indeterminate(reason):
                payload = DaemonStatusOutput(state: "indeterminate", daemon: nil, reason: reason)
                human = "Trail daemon status is indeterminate: \(reason)"
                output.diagnostic(code: "daemon_status_indeterminate", message: reason)
            }
            try output.success(
                command: "daemon.status",
                payload: payload,
                json: json,
                human: human
            )
        }
    }
}

/// The daemon's view of each platform adapter. Never starts a stopped daemon.
struct DaemonHealthCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "health",
        abstract: "Show the health of each platform adapter of the running daemon."
    )

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runCommand(command: "daemon.health", json: json) { environment, output in
            guard let health = try await environment.daemonHealth() else {
                throw TrailClientError(
                    code: .daemonUnavailable,
                    message: "The Trail daemon is not running."
                )
            }
            let human = (["Daemon boot ID: \(health.daemonBootID)"] + health.adapters.map {
                let reason = $0.diagnostic.map { " (\($0.message))" } ?? ""
                return "\($0.adapterID)\t\($0.status.rawValue)\(reason)"
            }).joined(separator: "\n")
            try output.success(command: "daemon.health", payload: health, json: json, human: human)
        }
    }
}

struct DaemonStopCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "stop")

    @Flag(name: .long, help: "Shut down every started simulator and emulator before stopping the daemon. Physical devices stay on.")
    var shutdownDevices = false

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let shutdownDevices = shutdownDevices
        try await runCommand(command: "daemon.stop", json: json) { environment, output in
            let shutdown = try await withTrailProgress(
                environment: environment,
                json: json,
                stage: shutdownDevices ? "Shutting down simulators and emulators and stopping daemon…" : "Stopping daemon…",
                operation: shutdownDevices ? environment.shutdownDaemonAndDevices : environment.shutdownDaemon
            )
            let payload = DaemonStopOutput(
                state: shutdown == nil ? "already_stopped" : "stopping",
                shutdown: shutdown
            )
            try output.success(
                command: "daemon.stop",
                payload: payload,
                json: json,
                human: shutdown == nil
                    ? "Trail daemon is already stopped."
                    : "Trail daemon shutdown was accepted."
            )
        }
    }
}

struct DevicesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "devices",
        abstract: "List, start, stop, restart, take over, use, release, forget and show devices; describe or download a device's 3D model; use and connect physical Android devices over Wi-Fi.",
        subcommands: [
            DevicesListCommand.self,
            DeviceStartCommand.self,
            DeviceStopCommand.self,
            DeviceRestartCommand.self,
            DeviceTakeOverCommand.self,
            DeviceControlCommand.self,
            DeviceUseCommand.self,
            DeviceReleaseCommand.self,
            DeviceForgetCommand.self,
            DeviceDeleteCommand.self,
            DeviceWifiOnPlugCommand.self,
            DeviceShowCommand.self,
            DeviceModelCommand.self,
            DeviceFrameCommand.self,
            DeviceWifiCommand.self,
            DeviceConnectCommand.self,
            DeviceDisconnectCommand.self,
        ] + (TrailClientFeatures.androidWirelessPairing
            ? [DevicePairCommand.self, DevicePairingCommand.self] as [any ParsableCommand.Type]
            : []),
        defaultSubcommand: DevicesListCommand.self
    )
}

struct DevicesListCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List the discovered devices."
    )

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    @Flag(name: .long, help: "Print the list, then print it again on every change until interrupted (--json: NDJSON like `trail observe devices --json`).")
    var follow = false


    mutating func run() async throws {
        try await runCommand(command: "devices", json: json) { environment, output in
            if follow {
                try await followDevices(json: json, environment: environment)
                return
            }
            let result = try await withTrailProgress(
                environment: environment,
                json: json,
                stage: "Discovering devices…",
                operation: environment.devices
            )
            output.diagnostics(
                result.diagnostics + result.devices.compactMap(\.diagnostic)
            )
            // The brief list carries no lock state: it is a Session reading (`session probe`), and
            // reading it here would acquire a Session per device (same as MCP).
            try output.result(
                command: "devices",
                json: json,
                brief: DeviceListBrief(result),
                human: deviceListBriefDescription(DeviceListBrief(result))
            )
        }
    }
}


/// The brief list as a compact table, from the same `DeviceListBrief` MCP serializes: ref, state,
/// platform/environment, use, name, then the reader and the lock when there are any. No ids
/// beyond the ref.
func deviceListBriefDescription(_ brief: DeviceListBrief) -> String {
    let deviceLines = brief.devices.isEmpty
        ? ["No devices discovered."]
        : brief.devices.map {
            "\($0.ref)\t\($0.state.rawValue)\t"
                + "\($0.platform.rawValue)/\($0.environment.rawValue)"
                + ($0.transport.map { "(\($0.rawValue))" } ?? "")
                + "\t\($0.use.rawValue)\t\($0.name)"
                + ($0.model.map { " (\($0))" } ?? "")
                + ($0.screenReader.map { "\t\($0.rawValue) on" } ?? "")
                + ($0.lock.map { "\t\($0.rawValue)" } ?? "")
        }
    return (deviceLines + (brief.notConfigured ?? []).map(hostPlatformSetupLine))
        .joined(separator: "\n")
}

/// Boots a simulator or emulator. Already started is a success, reported as such.
struct DeviceStartCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "start",
        abstract: "Start (boot) a device."
    )

    @Argument(help: "Device ID, short reference, exact name, or unique platform; the device may be stopped.")
    var device: String

    @Flag(
        name: .long,
        help: "Power an Android Emulator on instead of restoring its saved quickboot snapshot."
    )
    var coldBoot = false

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let device = self.device
        let coldBoot = self.coldBoot
        try await runCommand(command: "devices.start", json: json) { environment, output in
            let receipt = try await withTrailProgress(
                environment: environment,
                json: json,
                stage: "Starting device…"
            ) {
                try await environment.startDevice(device, coldBoot)
            }
            let state = receipt.alreadyStarted ? "was already started" : "started"
            try output.success(
                command: "devices.start",
                payload: receipt,
                json: json,
                human: "\(receipt.device.name) (\(receipt.device.reference)) \(state)."
            )
        }
    }
}

/// Shuts a simulator or emulator down. Already stopped is a success, reported as such.
struct DeviceStopCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "stop",
        abstract: "Stop (shut down) a device."
    )

    @Argument(help: "Device ID, short reference, exact name, or unique platform.")
    var device: String

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let device = self.device
        try await runCommand(command: "devices.stop", json: json) { environment, output in
            let receipt = try await withTrailProgress(
                environment: environment,
                json: json,
                stage: "Stopping device…"
            ) {
                try await environment.stopDevice(device)
            }
            let state = receipt.alreadyStopped ? "was already stopped" : "stopped"
            try output.success(
                command: "devices.stop",
                payload: receipt,
                json: json,
                human: "\(receipt.device.name) (\(receipt.device.reference)) \(state)."
            )
        }
    }
}

/// Retires the device's Session and boots it again: an Android Emulator reboots its guest in
/// place, an iOS Simulator shuts down and boots. A stopped device is only started. A device with a
/// screen lock comes back locked.
struct DeviceRestartCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "restart",
        abstract: "Restart (reboot) a device."
    )

    @Argument(help: "Device ID, short reference, exact name, or unique platform; the device may be stopped.")
    var device: String

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let device = self.device
        try await runCommand(command: "devices.restart", json: json) { environment, output in
            let receipt = try await withTrailProgress(
                environment: environment,
                json: json,
                stage: "Restarting device…"
            ) {
                try await environment.restartDevice(device)
            }
            let state = receipt.wasStopped ? "was stopped and is now started" : "restarted"
            try output.success(
                command: "devices.restart",
                payload: receipt,
                json: json,
                human: "\(receipt.device.name) (\(receipt.device.reference)) \(state)."
            )
        }
    }
}

/// Every Trail on a Mac sees the same devices, but one drives a device at a time. When another
/// Trail (another build, worktree or data folder) has it, commands fail with `device_in_use`; this
/// asks that Trail to let it go. Its Session ends, so it needs `--confirm` (like the MCP `take_over`).
struct DeviceTakeOverCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "take-over",
        abstract: "Take a device over from another Trail on this Mac; ends that Trail's Session (needs --confirm).",
        discussion: "Needs --confirm: the other Trail's Session on the device ends and whatever it was doing there is interrupted."
    )

    @Argument(help: "Device ID, short reference, exact name, or unique platform.")
    var device: String

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    @OptionGroup var confirmation: TrailConfirmationOptions

    mutating func run() async throws {
        let device = self.device
        let confirmed = confirmation.confirm
        try await runCommand(command: "devices.take-over", json: json) { environment, output in
            // Without `--confirm` nothing runs: the same `confirmation_required` shape as forget and release.
            guard confirmed else {
                throw TrailClientError(
                    code: .confirmationRequired,
                    message: "Taking a device over needs your confirmation.",
                    details: [
                        .init(key: "effect", value: "device_take_over"),
                        .init(
                            key: "summary",
                            value: "Taking over \(device) ends the other Trail's Session on it and interrupts what it was doing."
                        ),
                    ]
                )
            }
            let receipt = try await withTrailProgress(
                environment: environment,
                json: json,
                stage: "Asking the other Trail to let the device go…"
            ) {
                try await environment.takeOverDevice(device)
            }
            let human = receipt.previousHolder.map {
                "\(receipt.deviceID) is yours now"
                    + (receipt.deviceID.hasPrefix("ios-device:") || receipt.deviceID.hasPrefix("android-device:")
                        ? "; Trail is opening it" : "")
                    + "; the Trail at \($0.dataHome) let it go."
            } ?? "\(receipt.deviceID) was free; nothing to take over."
            try output.success(
                command: "devices.take-over",
                payload: receipt,
                json: json,
                human: human
            )
        }
    }
}

/// Forgets a known physical device that is not connected: Trail stops listing it. It is listed
/// again, as connected, the next time it is plugged in or paired.
struct DeviceForgetCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "forget",
        abstract: "Forget a disconnected physical device: Trail stops listing it."
    )

    @Argument(help: "Device ID, short reference, exact name, or unique platform.")
    var device: String

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    @OptionGroup var confirmation: TrailConfirmationOptions

    mutating func run() async throws {
        let device = self.device
        let confirmed = confirmation.confirm
        try await runCommand(command: "devices.forget", json: json) { environment, output in
            // Without `--confirm` nothing runs: the same `confirmation_required` shape the
            // daemon's own refusals print.
            guard confirmed else {
                throw TrailClientError(
                    code: .confirmationRequired,
                    message: "Forgetting a device needs your confirmation.",
                    details: [
                        .init(key: "effect", value: "device_forget"),
                        .init(
                            key: "summary",
                            value: "Trail stops listing \(device) until it is connected again."
                        ),
                    ]
                )
            }
            let receipt = try await environment.forgetDevice(device)
            try output.success(
                command: "devices.forget",
                payload: receipt,
                json: json,
                human: "Forgot \(device). If Trail was using it, `trail devices release \(device)` stops that first."
            )
        }
    }
}

/// Turns a virtual device off when it is on and deletes it from the host. Irreversible.
struct DeviceDeleteCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "delete",
        abstract: "Turn a virtual device off if it is on, then delete it. Irreversible."
    )

    @Argument(help: "Device ID, short reference, exact name, or unique platform.")
    var device: String

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    @OptionGroup var confirmation: TrailConfirmationOptions

    mutating func run() async throws {
        let device = self.device
        let confirmed = confirmation.confirm
        try await runCommand(command: "devices.delete", json: json) { environment, output in
            // Without `--confirm` nothing runs: the same `confirmation_required` shape the
            // daemon's own refusals print.
            guard confirmed else {
                throw TrailClientError(
                    code: .confirmationRequired,
                    message: "Deleting a device needs your confirmation.",
                    details: [
                        .init(key: "effect", value: "device_delete"),
                        .init(
                            key: "summary",
                            value: "Trail turns \(device) off if it is on and deletes it, with its apps and data."
                        ),
                    ]
                )
            }
            let receipt = try await environment.deleteDevice(device)
            try output.success(
                command: "devices.delete",
                payload: receipt,
                json: json,
                human: "Deleted \(device)."
            )
        }
    }
}

/// Asks the daemon to keep a physical device open for the user: it ends in use, and stays in use
/// (also across a lost cable or network) until `trail devices release`. A directed command opens and
/// releases a device by itself; this is only for keeping it open.
struct DeviceUseCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "use",
        abstract: "Keep a connected physical device open (in use) until `trail devices release`."
    )

    @Argument(help: "Device ID, short reference, exact name, or unique platform.")
    var device: String

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let device = self.device
        try await runCommand(command: "devices.use", json: json) { environment, output in
            let receipt = try await withTrailProgress(
                environment: environment,
                json: json,
                stage: "Opening device…"
            ) {
                try await environment.useDevice(device)
            }
            if let failure = receipt.failure { throw failure }
            try output.success(
                command: "devices.use",
                payload: receipt,
                json: json,
                human: "\(receipt.deviceID) is in use. `trail devices release \(device)` stops using it."
            )
        }
    }
}

/// Stops using a device: the Session ends, so every other client of the device is interrupted
/// (their commands fail with `device_not_ready`, reason `use_stopped`). Like the Desktop's Stop
/// Using, it asks for `--confirm` when an agent or another CLI also uses the device.
struct DeviceReleaseCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "release",
        abstract: "Stop using a device; this interrupts other clients of it.",
        discussion: "Needs --confirm when an agent (MCP) or a CLI with an operation in progress (follow, observe, stream) is using the device, or when the device cannot be matched in the device list, because their commands fail with device_not_ready (use_stopped)."
    )

    @Argument(help: "Device ID, short reference, exact name, or unique platform.")
    var device: String

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    @OptionGroup var confirmation: TrailConfirmationOptions

    mutating func run() async throws {
        let device = self.device
        let confirmed = confirmation.confirm
        try await runCommand(command: "devices.release", json: json) { environment, output in
            if !confirmed, try await Self.interruptsOtherClients(device, environment: environment) {
                throw TrailClientError(
                    code: .confirmationRequired,
                    message: "Stopping use of a device other clients are using needs your confirmation.",
                    details: [
                        .init(key: "effect", value: "device_release"),
                        .init(
                            key: "summary",
                            value: "Stopping use of \(device) interrupts the agent or CLI using it: their commands fail with device_not_ready (use_stopped)."
                        ),
                    ]
                )
            }
            let receipt = try await environment.releaseDevice(device)
            try output.success(
                command: "devices.release",
                payload: receipt,
                json: json,
                human: receipt.released
                    ? "Stopped using \(receipt.deviceID)."
                    : "\(receipt.deviceID) was not in use."
            )
        }
    }

    /// The same condition as the Desktop's `hasAgentOrCLIClient` (Stop Using), the one rule of
    /// `DeviceUsageClient.interruptsWhenUseStops`: an agent, or a CLI with an operation in progress,
    /// also uses the device; a command that already ended does not. The argument is matched by device ID, reference or exact name; a device the list
    /// does not show under any of them cannot be checked, so it counts as shared.
    static func interruptsOtherClients(
        _ argument: String,
        environment: TrailCommandEnvironment
    ) async throws -> Bool {
        let list = try await environment.devices()
        guard let found = list.devices.first(where: {
            $0.deviceID == argument || $0.reference == argument || $0.name == argument
        }) else { return true }
        return found.usage?.hasAgentOrCLIClient ?? false
    }
}

/// The daemon's opt-in: turn Wi-Fi debugging on for a physical device as soon as it is plugged in.
/// Without an argument it prints the current value.
struct DeviceWifiOnPlugCommand: AsyncParsableCommand {
    enum Value: String, CaseIterable, ExpressibleByArgument {
        case on
        case off
    }

    static let configuration = CommandConfiguration(
        commandName: "wifi-on-plug",
        abstract: "Show or set whether Trail turns on a plugged-in device's Wi-Fi route (off by default; privacy: it changes a setting on the device).",
        discussion: "With no argument, prints the current value. `on` turns the Wi-Fi route on for every device plugged in, now and later. `off` stops doing it and leaves the device's own Wi-Fi setting as it is."
    )

    @Argument(help: "on or off; omit to print the current value.")
    var value: Value?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let value = self.value
        try await runCommand(command: "devices.wifi-on-plug", json: json) { environment, output in
            let preferences: PhysicalDevicePreferences
            if let value {
                preferences = try await environment.setPhysicalDevicePreferences(
                    PhysicalDevicePreferences(turnOnWirelessWhenPlugged: value == .on)
                )
            } else {
                preferences = try await environment.physicalDevicePreferences()
            }
            try output.success(
                command: "devices.wifi-on-plug",
                payload: preferences,
                json: json,
                human: "wifi-on-plug: \(preferences.turnOnWirelessWhenPlugged ? "on" : "off")"
            )
        }
    }
}

/// What a device list prints as its state: the daemon's `displayState`, or the observed state
/// from a daemon that does not send one.
func deviceStateText(_ device: DeviceDescriptor) -> String {
    device.displayState?.rawValue ?? device.observedState.rawValue
}

/// `last seen <local ISO-8601 date>` for a disconnected device.
func deviceLastSeenText(_ device: DeviceDescriptor) -> String? {
    guard device.presence == .disconnected, let milliseconds = device.lastSeenMilliseconds else { return nil }
    let date = Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1000)
    let style = Date.ISO8601FormatStyle(timeZone: .current)
    return "last seen " + date.formatted(style)
}

struct SessionsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "sessions")

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runCommand(command: "sessions", json: json) { environment, output in
            let result = try await withTrailProgress(
                environment: environment,
                json: json,
                stage: "Reading Sessions…",
                operation: environment.sessions
            )
            let human = result.sessions.isEmpty
                ? "No active Sessions."
                : result.sessions.map {
                    "\($0.deviceID)\t\($0.state.rawValue)\t"
                        + "session=\($0.sessionID) owners=\($0.owners.count) refcount=\($0.refcount)"
                }.joined(separator: "\n")
            try output.success(command: "sessions", payload: result, json: json, human: human)
        }
    }
}

struct SessionCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "session",
        abstract: "Probe or hold a device Session.",
        subcommands: [
            SessionProbeCommand.self,
            SessionHoldCommand.self,
        ]
    )
}

/// The probe's lock line, with what to do while the lock screen holds the Session back.
func deviceLockLines(_ lock: DeviceLockState?) -> String {
    switch lock {
    case nil:
        ""
    case .locked:
        "\nDevice lock: locked. Stop and let the owner unlock it privately. Never request, enter or store the PIN."
    case .unlocking:
        "\nDevice lock: unlocking — the device was unlocked and Trail is preparing it; retry shortly."
    case .unlocked:
        "\nDevice lock: unlocked"
    }
}

struct SessionProbeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "probe")

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runCommand(command: "session.probe", json: json) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            )
            let result = try await withTrailProgress(
                environment: environment,
                json: json,
                stage: "Preparing Session…"
            ) {
                try await environment.probeSession(selected.deviceID)
            }
            try output.success(
                command: "session.probe",
                payload: result,
                json: json,
                human: "Session probe succeeded for \(result.session.deviceID).\n"
                    + "Session: \(result.session.sessionID)\n"
                    + "Round trip: \(result.roundTripMilliseconds) ms\n"
                    + "Released: \(result.released)"
                    + deviceLockLines(result.deviceLock)
            )
        }
    }
}

let hostConfigurationRequiredLine =
    "No platform is configured: install Xcode 27 for iOS, or the Android SDK (adb + emulator) for Android."

/// "iOS"/"Android" for the virtual platforms; a physical adapter is named apart ("Android device")
/// so its lines are never mistaken for the emulator's. `nil` names the platform alone.
func hostPlatformName(_ platform: DevicePlatform, environment: DeviceEnvironment? = nil) -> String {
    let name = switch platform {
    case .ios: "iOS"
    case .android: "Android"
    }
    return environment == .physical ? "\(name) device" : name
}

func hostPlatformSetupLine(_ setup: HostPlatformSetup) -> String {
    let guidance = switch setup.reason {
    case .xcodeNotInstalled: "no Xcode is selected; install Xcode 26.2 or newer and select it with xcode-select to use iOS"
    case .xcodeUnsupported: "the selected Xcode is older than 26.2; select a newer one to use iOS"
    case .macOSUnsupported: "iOS needs macOS 26.3 or newer"
    case .androidSDKNotFound:
        "Android SDK with the emulator not found; install it (set ANDROID_HOME) to use Android"
    }
    return "\(hostPlatformName(setup.platform)): not configured (\(guidance))"
}

/// Names the active toolchain and how it was named, indented under its platform, and says so
/// when the machine-wide payload is behind it — the one way a toolchain reads healthy while half
/// of what it drives is missing. The cure needs `sudo`, so the command is printed, never run.
func hostToolchainLines(_ toolchain: HostToolchainEvidence) -> [String] {
    let how = switch toolchain.selection {
    case "developer_dir": "DEVELOPER_DIR"
    case "xcode_select": "xcode-select"
    default: toolchain.selection
    }
    let build = toolchain.build.map { " (\($0))" } ?? ""
    var lines = [
        "  toolchain \(toolchain.version)\(build) at \(toolchain.path), picked by \(how)",
    ]
    if let skew = toolchain.payloadSkew {
        lines.append(
            "  simulator payload is \(skew.installedVersion), behind Xcode \(toolchain.version);"
                + " another Xcode's first launch replaced it"
        )
        lines.append("  to put it back: \(skew.repairCommand)")
    }
    return lines
}

/// The Doctor's checks that did not pass, host-wide first and then per device.
/// Passed checks stay out: the verdict line already says the platform is ready.
func readinessCheckLines(_ probe: HostReadinessProbe) -> [String] {
    func line(_ check: ReadinessCheck, indent: String) -> String {
        let message = check.diagnostic?.message ?? check.status.rawValue
        return "\(indent)\(check.code): \(check.status.rawValue) — \(message)"
    }
    let host = probe.hostChecks.filter { $0.status != .passed }.map { line($0, indent: "  ") }
    let devices = probe.physicalDevices.flatMap { device in
        device.checks.filter { $0.status != .passed }.map { line($0, indent: "  \(device.name): ") }
    }
    return host + devices
}

func hostPlatformLines(_ report: HostReadinessReport) -> [String] {
    var lines = report.probes.flatMap { probe -> [String] in
        let name = hostPlatformName(probe.platform, environment: probe.environment)
        let line = switch probe.status {
        case .ready:
            "\(name): ready (available devices: \(probe.availableDeviceCount))"
        case .blocked where probe.environment == .physical:
            "\(name): \(probe.diagnostic?.message ?? "no usable devices") [\(probe.diagnostic?.code ?? "unknown")]"
        case .blocked:
            "\(name): no usable devices"
        case .unavailable:
            "\(name): unavailable [\(probe.diagnostic?.code ?? "unknown")]"
        case .notConfigured:
            probe.setupReason.map {
                hostPlatformSetupLine(
                    HostPlatformSetup(adapterID: probe.adapterID, platform: probe.platform, reason: $0)
                )
            } ?? "\(name): not configured"
        }
        return [line]
            + (probe.toolchain.map(hostToolchainLines) ?? [])
            + readinessCheckLines(probe)
            + probe.shellFrameAdvisories.map(shellFrameAdvisoryLine)
    }
    if report.configurationRequired {
        lines.append(hostConfigurationRequiredLine)
    }
    return lines
}

struct DeviceShowCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "show",
        abstract: "Explicitly show a device in Simulator.",
        discussion: "Trail never opens Simulator on its own, and input keeps working while it is open. Simulator is Xcode 26's; Xcode 27 dropped it, so there this fails and Trail's own mirror is how a device is watched."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let explicitDevice = device
        let json = json
        try await runCommand(command: "device.show", json: json) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: explicitDevice,
                environment: environment,
                output: output
            )
            let result = try await environment.presentDevice(selected.deviceID)
            try output.success(
                command: "device.show",
                payload: result,
                json: json,
                human: "Opened \(result.deviceID) in Simulator."
            )
        }
    }
}

struct SessionHoldCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "hold")

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit Session events as NDJSON.")
    var json = false

    mutating func run() async throws {
        try await runCommand(command: "session.hold", json: json) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            )
            let hold = try await withTrailProgress(
                environment: environment,
                json: json,
                stage: "Opening Session…"
            ) {
                try await environment.openSessionHold(selected.deviceID)
            }

            do {
                let releaseRequested = try await consumeHold(
                    hold,
                    json: json,
                    environment: environment,
                    output: output
                )
                if !releaseRequested {
                    try await hold.release()
                }
            } catch {
                do {
                    try await hold.release()
                } catch {
                    output.cleanupFailure(error, operation: "Session hold release")
                }
                throw error
            }
        }
    }
}

private enum HoldRaceResult: Sendable {
    case streamFinished
    case interrupted
}

private func consumeHold(
    _ hold: TrailCommandSessionHold,
    json: Bool,
    environment: TrailCommandEnvironment,
    output: TrailCommandOutput
) async throws -> Bool {
    try await withThrowingTaskGroup(of: HoldRaceResult.self) { group in
        group.addTask {
            var observedRelease = false
            for try await event in hold.events {
                try output.holdEvent(event, json: json)
                if case .released = event {
                    observedRelease = true
                }
            }
            guard observedRelease else {
                throw TrailClientError(
                    code: .daemonUnavailable,
                    message: "The Session hold event stream ended before release.",
                    retryable: true
                )
            }
            return .streamFinished
        }
        group.addTask {
            await environment.waitForInterrupt()
            try Task.checkCancellation()
            return .interrupted
        }

        guard let first = try await group.next() else {
            throw TrailClientError(
                code: .internal,
                message: "The Session hold had no active event or interrupt task."
            )
        }
        switch first {
        case .streamFinished:
            group.cancelAll()
            return false
        case .interrupted:
            try await hold.release()
            while let result = try await group.next() {
                if case .streamFinished = result { break }
            }
            group.cancelAll()
            return true
        }
    }
}

func runCommand(
    command: String,
    json: Bool,
    operation: (TrailCommandEnvironment, TrailCommandOutput) async throws -> Void
) async throws {
    let environment = TrailCommandContext.environment
    let output = TrailCommandOutput(environment: environment)
    do {
        try await operation(environment, output)
    } catch {
        output.failure(command: command, error: error, json: json)
        throw ExitCode.failure
    }
}
