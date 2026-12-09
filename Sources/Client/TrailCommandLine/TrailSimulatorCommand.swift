import ArgumentParser
import Foundation
import TrailClient

struct SimulatorCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "simulator",
        abstract: "See and change how Trail runs iOS Simulators.",
        subcommands: [ServicesCommand.self, SlimNowCommand.self, MeasureCommand.self]
    )
}

struct ServicesCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "services",
        abstract: "The system services Trail turns off in a Simulator, and who turned what on.",
        subcommands: [
            ServicesListCommand.self,
            ServicesEnableCommand.self,
            ServicesDisableCommand.self,
            ServicesResetCommand.self,
            ServicesOnCommand.self,
            ServicesOffCommand.self,
            ServicesClearWidgetsCommand.self,
            ServicesRestoreHomeCommand.self,
            ServicesCancelHomeCommand.self,
        ]
    )
}

struct ServicesListCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "What is on and off, what a device is actually running, and what is waiting for an answer."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Option(name: .long, help: "Bundle ID of an installed app: group the services by what it declares.")
    var app: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let explicitDeviceID = device
        let bundleID = app
        let emitJSON = json
        try await runCommand(command: "simulator services list", json: emitJSON) { environment, output in
            // Reading an app's bundle needs the device it is installed on.
            let deviceID: String? = if bundleID == nil {
                try await optionalDeviceID(explicitDeviceID, environment: environment, output: output)
            } else {
                try await selectDevice(
                    explicitDeviceID: explicitDeviceID,
                    environment: environment,
                    output: output
                ).deviceID
            }
            let catalog = try await environment.simulatorProfileCatalog()
            let profile = try await environment.simulatorProfile(deviceID, bundleID)
            try output.success(
                command: "simulator services list",
                payload: SimulatorServicesPayload(catalog: catalog, profile: profile),
                json: emitJSON,
                human: SimulatorProfileText.list(catalog: catalog, profile: profile)
            )
        }
    }
}

struct ServicesEnableCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "enable",
        abstract: "Turn a service on, or every one with --all, and keep it on for this device."
    )

    @Argument(help: "Feature identifier, as `simulator services list` prints it.")
    var feature: String?

    @Flag(name: .long, help: "Every service in the list at once.")
    var all = false

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Option(name: .long, help: "What made you turn it on; it is kept with the choice.")
    var reason: String = "user"

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func validate() throws {
        guard (feature == nil) == all else {
            throw ValidationError("Name one service, or pass --all.")
        }
    }

    mutating func run() async throws {
        guard let feature else {
            try await changeAll(enabled: true, device: device, reason: reason, json: json)
            return
        }
        try await changeFeature(
            feature,
            enabled: true,
            device: device,
            reason: reason,
            json: json
        )
    }
}

struct ServicesDisableCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "disable",
        abstract: "Turn a service off, or every one with --all, and keep it off for this device."
    )

    @Argument(help: "Feature identifier, as `simulator services list` prints it.")
    var feature: String?

    @Flag(name: .long, help: "Every service in the list at once.")
    var all = false

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Option(name: .long, help: "What made you turn it off; it is kept with the choice.")
    var reason: String = "user"

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func validate() throws {
        guard (feature == nil) == all else {
            throw ValidationError("Name one service, or pass --all.")
        }
    }

    mutating func run() async throws {
        guard let feature else {
            try await changeAll(enabled: false, device: device, reason: reason, json: json)
            return
        }
        try await changeFeature(
            feature,
            enabled: false,
            device: device,
            reason: reason,
            json: json
        )
    }
}

struct ServicesResetCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "reset",
        abstract: "Load every service back now, and forget this device's own choices."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let explicitDeviceID = device
        let emitJSON = json
        try await runCommand(command: "simulator services reset", json: emitJSON) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: explicitDeviceID,
                environment: environment,
                output: output
            )
            _ = try await environment.changeSimulatorProfile(.restoreStock, selected.deviceID)
            let profile = try await environment.changeSimulatorProfile(
                .resetDevice,
                selected.deviceID
            )
            try output.success(
                command: "simulator services reset",
                payload: profile,
                json: emitJSON,
                human: SimulatorProfileText.changed(profile, what: "every service is back on")
            )
        }
    }
}

struct ServicesOnCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "on",
        abstract: "Let Trail turn services off from now on, for one device or for all of them."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await setSlim(enabled: true, device: device, json: json)
    }
}

struct ServicesOffCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "off",
        abstract: "Leave Simulators exactly as Apple ships them."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await setSlim(enabled: false, device: device, json: json)
    }
}

/// Apple's widgets on the home screen keep their own processes running. Clearing them edits the
/// person's layout, so Trail only offers it; it lands at the next boot Trail does.
struct ServicesClearWidgetsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "clear-widgets",
        abstract: "Take Apple's widgets off a Simulator's home screen at its next boot, keeping a copy."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let explicitDeviceID = device
        let emitJSON = json
        try await runCommand(command: "simulator services clear-widgets", json: emitJSON) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: explicitDeviceID,
                environment: environment,
                output: output
            )
            let profile = try await environment.changeSimulatorProfile(.clearAppleWidgets, selected.deviceID)
            try output.success(
                command: "simulator services clear-widgets",
                payload: profile,
                json: emitJSON,
                human: SimulatorProfileText.homeLayoutChanged(profile)
            )
        }
    }
}

struct ServicesRestoreHomeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "restore-home",
        abstract: "Put back a Simulator's home screen from before its widgets were cleared, at its next boot."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let explicitDeviceID = device
        let emitJSON = json
        try await runCommand(command: "simulator services restore-home", json: emitJSON) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: explicitDeviceID,
                environment: environment,
                output: output
            )
            let profile = try await environment.changeSimulatorProfile(.restoreHomeLayout, selected.deviceID)
            try output.success(
                command: "simulator services restore-home",
                payload: profile,
                json: emitJSON,
                human: SimulatorProfileText.homeLayoutChanged(profile)
            )
        }
    }
}

struct ServicesCancelHomeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cancel-home",
        abstract: "Take back a home screen change that is still waiting for the next boot."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let explicitDeviceID = device
        let emitJSON = json
        try await runCommand(command: "simulator services cancel-home", json: emitJSON) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: explicitDeviceID,
                environment: environment,
                output: output
            )
            let profile = try await environment.changeSimulatorProfile(.cancelHomeLayoutChange, selected.deviceID)
            try output.success(
                command: "simulator services cancel-home",
                payload: profile,
                json: emitJSON,
                human: SimulatorProfileText.homeLayoutChanged(profile)
            )
        }
    }
}

struct SlimNowCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "slim-now",
        abstract: "Unload the profile's services in a Simulator that is already running, writing nothing to it."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let explicitDeviceID = device
        let emitJSON = json
        try await runCommand(command: "simulator slim-now", json: emitJSON) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: explicitDeviceID,
                environment: environment,
                output: output
            )
            let profile = try await environment.changeSimulatorProfile(.slimNow, selected.deviceID)
            try output.success(
                command: "simulator slim-now",
                payload: profile,
                json: emitJSON,
                human: SimulatorProfileText.changed(profile, what: "slimmed in place")
            )
        }
    }
}

struct MeasureCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "measure",
        abstract: "What a booted Simulator costs the host right now."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Option(name: .long, help: "How many of the heaviest processes to name.")
    var top: Int = 0

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let explicitDeviceID = device
        let topCount = top
        let emitJSON = json
        try await runCommand(command: "simulator measure", json: emitJSON) { environment, output in
            let selected = try await selectDevice(
                explicitDeviceID: explicitDeviceID,
                environment: environment,
                output: output
            )
            let measurement = try await environment.measureSimulatorProfile(
                selected.deviceID,
                topCount
            )
            try output.success(
                command: "simulator measure",
                payload: measurement,
                json: emitJSON,
                human: SimulatorProfileText.measurement(measurement)
            )
        }
    }
}

// MARK: - Shared

/// `list` is the one command that answers without a device: the global profile is a real answer.
private func optionalDeviceID(
    _ explicitDeviceID: String?,
    environment: TrailCommandEnvironment,
    output: TrailCommandOutput
) async throws -> String? {
    guard explicitDeviceID != nil else { return nil }
    return try await selectDevice(
        explicitDeviceID: explicitDeviceID,
        environment: environment,
        output: output
    ).deviceID
}

private func changeFeature(
    _ feature: String,
    enabled: Bool,
    device: String?,
    reason: String,
    json: Bool
) async throws {
    let command = enabled ? "simulator services enable" : "simulator services disable"
    try await runCommand(command: command, json: json) { environment, output in
        let selected = try await selectDevice(
            explicitDeviceID: device,
            environment: environment,
            output: output
        )
        let change: TrailSimulatorProfileChange = enabled
            ? .enableFeature(feature, reason: reason)
            : .disableFeature(feature, reason: reason)
        let profile = try await environment.changeSimulatorProfile(change, selected.deviceID)
        try output.success(
            command: command,
            payload: profile,
            json: json,
            human: SimulatorProfileText.changed(
                profile,
                what: "\(feature) is \(enabled ? "on" : "off")"
            )
        )
    }
}

private func changeAll(
    enabled: Bool,
    device: String?,
    reason: String,
    json: Bool
) async throws {
    let command = enabled ? "simulator services enable" : "simulator services disable"
    try await runCommand(command: command, json: json) { environment, output in
        let selected = try await selectDevice(
            explicitDeviceID: device,
            environment: environment,
            output: output
        )
        let profile = try await environment.changeSimulatorProfile(
            .setAll(enabled: enabled, reason: reason),
            selected.deviceID
        )
        try output.success(
            command: command,
            payload: profile,
            json: json,
            human: SimulatorProfileText.changed(
                profile,
                what: enabled ? "every service is on" : "every service is off"
            )
        )
    }
}

private func setSlim(
    enabled: Bool,
    device: String?,
    json: Bool
) async throws {
    let command = enabled ? "simulator services on" : "simulator services off"
    try await runCommand(command: command, json: json) { environment, output in
        var deviceID: String?
        if device != nil {
            deviceID = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            ).deviceID
        }
        let profile = try await environment.changeSimulatorProfile(
            .setSlim(enabled: enabled),
            deviceID
        )
        try output.success(
            command: command,
            payload: profile,
            json: json,
            human: SimulatorProfileText.changed(
                profile,
                what: enabled ? "Trail turns services off from the next boot" : "stock from the next boot"
            )
        )
    }
}

struct SimulatorServicesPayload: Encodable, Sendable {
    let catalog: TrailSimulatorProfileCatalog
    let profile: TrailSimulatorProfile
}

enum SimulatorProfileText {
    static func list(
        catalog: TrailSimulatorProfileCatalog,
        profile: TrailSimulatorProfile
    ) -> String {
        var lines: [String] = []
        lines.append(
            "Simulators: \(profile.slimEnabled ? "slim" : "stock"), catalog v\(catalog.version)"
        )

        if let deviceID = profile.deviceID {
            lines.append("Device \(deviceID):")
            if let settings = profile.settings {
                lines.append("  services: \(settings.slimEnabled ? "Trail turns some off" : "stock")")
            }
            if let state = profile.state {
                lines.append("  running: \(state.condition.rawValue)\(phaseSuffix(state))")
                if !state.effectiveDisabled.isEmpty {
                    lines.append("  services off: \(state.effectiveDisabled.count)")
                }
                if !state.lost.isEmpty {
                    lines.append("  not honored by the guest: \(state.lost.joined(separator: ", "))")
                }
                if !state.runningButDisabled.isEmpty {
                    lines.append(
                        "  disabled but still alive: \(state.runningButDisabled.joined(separator: ", "))"
                    )
                }
                for enabled in state.liveEnabledFeatures {
                    lines.append("  \(enabled.feature): on, because \(enabled.reason)")
                }
            } else {
                lines.append("  running: not touched by this daemon")
            }
            for notice in profile.notices {
                lines.append("  ! \(noticeText(notice))")
            }
            if let home = profile.homeLayout.flatMap(homeLayoutText) {
                lines.append("  home screen: \(home)")
            }
        }

        let settings = profile.settings ?? TrailSimulatorProfileSettings(
            slimEnabled: profile.slimEnabled,
            enabledFeatures: [],
            disabledFeatures: [],
            keepLabels: []
        )
        func row(_ feature: TrailSimulatorFeature) -> String {
            let mark = settings.isOn(feature) ? "on " : "off"
            return "  [\(mark)] \(feature.id)  (\(feature.labels.count) services)"
        }
        if let application = profile.application {
            let declared = application.declaredFeatures
            for use in TrailSimulatorFeatureUse.allCases {
                let features = catalog.listedFeatures.filter {
                    TrailSimulatorFeatureUse.of($0, declared: declared) == use
                }
                guard !features.isEmpty else { continue }
                lines.append(sectionTitle(use, bundleID: application.bundleID))
                for feature in features {
                    let evidence = application.features.first { $0.feature == feature.id }?.evidence
                    lines.append(row(feature) + (evidence.map { "  declares \($0)" } ?? ""))
                }
            }
        } else {
            lines.append("Features:")
            for feature in catalog.listedFeatures {
                lines.append(row(feature))
            }
        }
        let hidden = catalog.features.filter(\.hidden)
        if !hidden.isEmpty {
            lines.append(
                "Always off when Trail slims a Simulator (nothing an app reaches): \(hidden.map(\.id).joined(separator: ", "))"
            )
        }
        return lines.joined(separator: "\n")
    }

    static func changed(_ profile: TrailSimulatorProfile, what: String) -> String {
        var lines = ["\(profile.deviceID ?? "Simulators"): \(what)."]
        if let state = profile.state {
            lines.append("Running: \(state.condition.rawValue)\(phaseSuffix(state)), \(state.effectiveDisabled.count) services off.")
            if !state.runningButDisabled.isEmpty {
                lines.append(
                    "Still alive after the retries: \(state.runningButDisabled.joined(separator: ", "))."
                )
            }
        }
        for notice in profile.notices {
            lines.append("! \(noticeText(notice))")
        }
        return lines.joined(separator: "\n")
    }

    static func measurement(_ measurement: TrailSimulatorMeasurement) -> String {
        guard measurement.booted, let count = measurement.processCount else {
            return "\(measurement.deviceID) is not booted. Host load \(rounded(measurement.hostLoadAverage1m)), swap \(megabytes(measurement.hostSwapUsedBytes)) MB."
        }
        var lines = [
            "\(measurement.deviceID): \(count) processes, \(megabytes(measurement.physicalFootprintBytes ?? 0)) MB.",
            "Host load \(rounded(measurement.hostLoadAverage1m)), swap \(megabytes(measurement.hostSwapUsedBytes)) MB.",
        ]
        for process in measurement.heaviest {
            lines.append("  \(process.name): \(megabytes(process.physicalFootprintBytes)) MB")
        }
        return lines.joined(separator: "\n")
    }

    static func homeLayoutChanged(_ profile: TrailSimulatorProfile) -> String {
        let device = profile.deviceID ?? "The Simulator"
        guard let home = profile.homeLayout.flatMap(homeLayoutText) else {
            return "\(device): home screen unchanged."
        }
        return "\(device): \(home)"
    }

    /// One sentence about the home screen, or nil when there is nothing to say or offer.
    static func homeLayoutText(_ layout: TrailSimulatorHomeLayout) -> String? {
        switch layout.pending {
        case .clearAppleWidgets:
            return "Apple's widgets come off at the next boot Trail does; a copy of the layout is kept. Take it back with: trail simulator services cancel-home"
        case .restore:
            return "the layout from before the widgets were cleared comes back at the next boot Trail does. Take it back with: trail simulator services cancel-home"
        case nil:
            break
        }
        if let count = layout.appleWidgets, count > 0 {
            let noun = count == 1 ? "widget" : "widgets"
            let holding = layout.appleWidgetsFootprintBytes.map { ", holding \(megabytes($0)) MB now" } ?? ""
            return "\(count) Apple \(noun)\(holding). Clear them at the next boot with: trail simulator services clear-widgets"
        }
        if layout.canRestore {
            return "Apple's widgets were cleared. Put them back with: trail simulator services restore-home"
        }
        return nil
    }

    static func noticeText(_ notice: TrailSimulatorFeatureNotice) -> String {
        switch notice.origin {
        case .action:
            "\(notice.feature) is off, so \(notice.evidence) did not run. Turn it on with: trail simulator services enable \(notice.feature)"
        case .application:
            "\(notice.bundleID ?? "the app") looks like it uses \(notice.feature) (\(notice.evidence)), which is off. Turn it on with: trail simulator services enable \(notice.feature)"
        }
    }

    private static func sectionTitle(_ use: TrailSimulatorFeatureUse, bundleID: String) -> String {
        switch use {
        case .uses: "\(bundleID) declares:"
        case .mayUse: "\(bundleID) may use (nothing in the bundle says):"
        case .doesNotUse: "\(bundleID) does not use (it would have to declare these):"
        case .device: "Device:"
        }
    }

    private static func phaseSuffix(_ state: TrailSimulatorProfileState) -> String {
        guard let phase = state.phase else { return "" }
        return " (\(phase.rawValue))"
    }

    private static func megabytes(_ bytes: UInt64) -> Int {
        Int(bytes / 1_048_576)
    }

    private static func rounded(_ value: Double) -> String {
        String(format: "%.1f", value)
    }
}
