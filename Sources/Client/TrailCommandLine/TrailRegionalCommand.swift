import ArgumentParser
import Foundation
import TrailClient

/// `trail regional`: language, region, time zone and time of the device, the same operations as
/// the MCP tool `get_regional_settings`/`set_regional_settings` and the Desktop's Info.
struct TrailCommandRegionalEnvironment: Sendable {
    let read: @Sendable (String) async throws -> RegionalSettingsResult
    let change: @Sendable (String, RegionalChanges, [String], Bool) async throws -> RegionalChangeResult

    static let unavailable = Self(
        read: { _ in try refuse() },
        change: { _, _, _, _ in try refuse() }
    )

    static func live(client: TrailClient) -> Self {
        Self(
            read: { try await client.regionalSettings(deviceID: $0) },
            change: { deviceID, changes, arguments, dryRun in
                dryRun
                    ? try await client.previewRegionalChanges(deviceID: deviceID, changes: changes)
                    : try await client.applyRegionalChanges(
                        deviceID: deviceID,
                        changes: changes,
                        relaunchArguments: arguments
                    )
            }
        )
    }

    private static func refuse<Result>() throws -> Result {
        throw TrailClientError(code: .capabilityUnavailable, message: "Language, region and time are unavailable.")
    }
}

struct RegionalCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "regional",
        abstract: "Read or change the device's language, region, time zone and time.",
        discussion: "iOS restarts the home screen for a language, region or time zone change and reopens "
            + "the app under test when it was open; its clock is the Mac's, so a custom time goes on "
            + "the status bar only. Android applies everything live. A physical iPhone takes one language "
            + "(restarts the home screen ~5 s later), the region at once; its time zone is read only "
            + "(iOS ignores a write of it: change it on the device, in Settings > General > Date & Time). --dry-run says what would happen.",
        subcommands: [Get.self, Change.self, Auto.self]
    )

    struct Get: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "get", abstract: "Read the settings.")
        @Option(name: .long, help: TrailCLIHelp.device) var device: String?
        @Flag(name: .long, help: "Emit one stable JSON result envelope.") var json = false

        mutating func run() async throws {
            try await runRegionalCommand(command: "regional.get", device: device, json: json) { environment, deviceID in
                let result = try await environment.regional.read(deviceID)
                return (result, regionalText(result.settings))
            }
        }
    }

    struct Change: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "set",
            abstract: "Change language, region, time zone or time together."
        )
        @Option(name: .long, help: "Preferred language, BCP 47; repeat for the order (pt-BR, en-US).")
        var language: [String] = []
        @Option(name: .long, help: "Region, ISO 3166-1 (BR). iOS only; Android takes the language's.")
        var region: String?
        @Option(name: .long, help: "Time zone, IANA (America/Sao_Paulo).") var timeZone: String?
        @Option(name: .long, help: "Custom time, ISO 8601 (2026-12-24T23:59:00-03:00).") var time: String?
        @Option(
            name: .long,
            help: "Where the custom time goes: statusBar (iOS), application (iOS), manual (Android). Default: the device's only custom mode."
        )
        var timeMode: String?
        @Option(name: .long, parsing: .upToNextOption, help: "Launch arguments the app reopens with.")
        var relaunchArguments: [String] = []
        @Flag(name: .long, help: "Say what would change and its effect; change nothing.") var dryRun = false
        @Option(name: .long, help: TrailCLIHelp.device) var device: String?
        @Flag(name: .long, help: "Emit one stable JSON result envelope.") var json = false

        mutating func run() async throws {
            let languages = language
            let region = region
            let zone = timeZone.map(RegionalTimeZone.identifier)
            let time = try time.map(parseTime)
            let modeName = timeMode
            let arguments = relaunchArguments
            let dryRun = dryRun
            // A mode with no custom time would be dropped silently.
            if modeName != nil, time == nil {
                throw ValidationError("--time-mode needs --time.")
            }
            guard !languages.isEmpty || region != nil || zone != nil || time != nil else {
                throw ValidationError("Give at least one of --language, --region, --time-zone or --time.")
            }
            try await runRegionalCommand(command: "regional.set", device: device, json: json) { environment, deviceID in
                var clock: RegionalClock?
                if let time {
                    let settings = try await environment.regional.read(deviceID).settings
                    clock = RegionalClock(mode: try customMode(modeName, settings: settings), customTime: time)
                }
                let changes = RegionalChanges(
                    languages: languages.isEmpty ? nil : languages,
                    region: region,
                    timeZone: zone,
                    clock: clock
                )
                let result = try await environment.regional.change(deviceID, changes, arguments, dryRun)
                return (result, changeText(result))
            }
        }
    }

    struct Auto: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "auto",
            abstract: "Back to the automatic time zone or time (the Mac's on iOS, the network's on Android)."
        )
        @Flag(name: .long, help: "Automatic time zone.") var timeZone = false
        @Flag(name: .long, help: "Automatic time.") var time = false
        @Flag(name: .long, help: "Say what would change and its effect; change nothing.") var dryRun = false
        @Option(name: .long, help: TrailCLIHelp.device) var device: String?
        @Flag(name: .long, help: "Emit one stable JSON result envelope.") var json = false

        mutating func run() async throws {
            guard timeZone || time else {
                throw ValidationError("Give --time-zone, --time or both.")
            }
            let changes = RegionalChanges(
                timeZone: timeZone ? .automatic : nil,
                clock: time ? .automatic : nil
            )
            let dryRun = dryRun
            try await runRegionalCommand(command: "regional.auto", device: device, json: json) { environment, deviceID in
                let result = try await environment.regional.change(deviceID, changes, [], dryRun)
                return (result, changeText(result))
            }
        }
    }
}

private func parseTime(_ text: String) throws -> Date {
    let styles: [Date.ISO8601FormatStyle] = [
        .iso8601,
        Date.ISO8601FormatStyle(includingFractionalSeconds: true),
    ]
    for style in styles {
        if let date = try? style.parse(text) { return date }
    }
    throw ValidationError("--time takes ISO 8601 with a zone, like 2026-12-24T23:59:00-03:00.")
}

/// The mode asked for, or the device's only custom one. It runs once the device answered, so a
/// refusal is a typed client error (a `ValidationError` there would surface as `internal`).
private func customMode(_ name: String?, settings: RegionalSettings) throws -> RegionalTimeMode {
    let custom = settings.capabilities.timeModes.filter(\.usesCustomTime)
    guard !custom.isEmpty else {
        throw TrailClientError(
            code: .capabilityUnavailable,
            message: "This device keeps automatic time; it takes no custom time.",
            details: [.init(key: "platform", value: settings.capabilities.platform.rawValue)]
        )
    }
    let accepted = custom.map(\.rawValue).joined(separator: " or ")
    if let name {
        guard let mode = RegionalTimeMode(rawValue: name), custom.contains(mode) else {
            throw TrailClientError(code: .invalidArgument, message: "This device takes --time-mode \(accepted).")
        }
        return mode
    }
    guard custom.count == 1, let only = custom.first else {
        throw TrailClientError(code: .invalidArgument, message: "Choose --time-mode \(accepted).")
    }
    return only
}

private func regionalText(_ settings: RegionalSettings) -> String {
    let zone = switch settings.timeZone {
    case .automatic: "\(settings.effectiveTimeZone) (automatic)"
    case .identifier(let identifier): identifier
    }
    let time = switch settings.clock.mode {
    case .automatic: "automatic"
    default: "\(settings.clock.mode.rawValue) \(settings.clock.customTime.map { $0.formatted(.iso8601) } ?? "")"
    }
    return [
        "Languages: \(settings.languages.joined(separator: ", "))",
        "Region: \(settings.region ?? "-")",
        "Time zone: \(zone)",
        "Time: \(time)",
    ].joined(separator: "\n")
}

private func changeText(_ result: RegionalChangeResult) -> String {
    if result.pending.isEmpty { return "Nothing to change: the device already has it." }
    let effect = result.effect.isImmediate
        ? "applies now"
        : [
            result.effect.restartsHomeScreen ? "restarts the home screen" : nil,
            result.effect.relaunchesApplication ? "reopens the app if open" : nil,
        ].compactMap(\.self).joined(separator: " and ")
    guard let receipt = result.receipt else { return "Would change; \(effect)." }
    var lines = ["Changed."]
    if receipt.restartedHomeScreen { lines.append("Home screen restarted.") }
    if let app = receipt.relaunchedApplicationID { lines.append("Reopened \(app).") }
    return (lines + [regionalText(result.settings)]).joined(separator: "\n")
}

private func runRegionalCommand<Payload: Encodable & Sendable>(
    command: String,
    device: String?,
    json: Bool,
    operation: @escaping @Sendable (TrailCommandEnvironment, String) async throws -> (Payload, String)
) async throws {
    try await runCommand(command: command, json: json) { environment, output in
        let selected = try await selectDevice(explicitDeviceID: device, environment: environment, output: output)
        let (payload, human) = try await operation(environment, selected.deviceID)
        try output.success(command: command, payload: payload, json: json, human: human)
    }
}
