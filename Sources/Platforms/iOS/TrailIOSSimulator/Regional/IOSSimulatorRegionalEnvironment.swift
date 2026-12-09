import Foundation
import Synchronization
import TrailLogging
import TrailRuntime

/// The time zone Trail set on a Simulator, kept across its reboots.
///
/// `launchctl setenv TZ` lives in the running `launchd_sim` and ends with it, while the language
/// and region live in the device's own preferences and survive. The record lets the next Session
/// on that device put the time zone back.
public struct IOSSimulatorTimeZoneRecord: Codable, Hashable, Sendable {
    /// IANA identifier the device should run in.
    public let timeZone: String
    /// The boot the time zone is known to be in place for; nil right after Trail set it, before a
    /// Session open confirmed it.
    public let bootIdentity: String?

    public init(timeZone: String, bootIdentity: String?) {
        self.timeZone = timeZone
        self.bootIdentity = bootIdentity
    }
}

/// One JSON file per device under `<data>/regional/ios/`, named `<prefix>-<udid>.json`.
public struct IOSSimulatorRegionalRecordFiles<Record: Codable & Sendable>: Sendable {
    public let directory: URL
    private let prefix: String

    public init(dataDirectory: URL, prefix: String) {
        directory = dataDirectory
            .appendingPathComponent("regional", isDirectory: true)
            .appendingPathComponent("ios", isDirectory: true)
        self.prefix = prefix
    }

    public func load(_ deviceID: DeviceID) throws -> Record? {
        let url = file(for: deviceID)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(Record.self, from: Data(contentsOf: url))
    }

    public func save(_ record: Record, for deviceID: DeviceID) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(record).write(to: file(for: deviceID), options: .atomic)
    }

    public func remove(_ deviceID: DeviceID) throws {
        let url = file(for: deviceID)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private func file(for deviceID: DeviceID) -> URL {
        let safe = deviceID.nativeIdentifier.map {
            $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_"
        }
        return directory.appendingPathComponent("\(prefix)-\(String(safe)).json")
    }
}

public typealias IOSSimulatorTimeZoneFiles = IOSSimulatorRegionalRecordFiles<IOSSimulatorTimeZoneRecord>

extension IOSSimulatorRegionalRecordFiles where Record == IOSSimulatorTimeZoneRecord {
    public init(dataDirectory: URL) {
        self.init(dataDirectory: dataDirectory, prefix: "time-zone")
    }
}

/// What a Simulator's runtime offers for language, region and time zone; a list is `nil` when the runtime did not
/// give it.
public struct IOSSimulatorRegionalSupport: Sendable, Equatable {
    /// BCP 47, as Settings offers them for the device language.
    public let languages: [String]?
    /// ISO 3166 region codes.
    public let regions: [String]?
    /// IANA identifiers.
    public let timeZones: [String]?

    public init(languages: [String]?, regions: [String]?, timeZones: [String]?) {
        self.languages = languages
        self.regions = regions
        self.timeZones = timeZones
    }

    /// From the guest tool's one JSON object; `nil` when it is not one, or lists nothing at all.
    init?(json: String) {
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            return nil
        }
        func list(_ key: String) -> [String]? {
            guard let values = object[key] as? [String], !values.isEmpty else { return nil }
            return values
        }
        self.init(languages: list("languages"), regions: list("regions"), timeZones: list("timeZones"))
        if languages == nil, regions == nil, timeZones == nil { return nil }
    }
}

/// The parts of a booted Simulator's regional state that live in its `launchd_sim`: the time zone
/// every process starts with, and SpringBoard, which reads language, region and time zone only
/// when it starts.
///
/// Every call crosses into the guest through `simctl spawn` (about 0.3–1 s each).
public struct IOSSimulatorRegionalEnvironment: Sendable {
    /// SpringBoard back and running after a restart, measured at 3–6 s for the notification reset.
    public static let springBoardReturnTimeout: Duration = .seconds(30)
    /// Per-spawn bound of the best-effort restore at Session open.
    static let restoreCallTimeoutNanoseconds: UInt64 = 5_000_000_000
    static let restoreReturnTimeout: Duration = .seconds(10)
    static let springBoardTarget = "system/com.apple.SpringBoard"
    private static let logger = TrailLogger(.ios, "regional.environment")

    private let xcrunPath: String
    private let commandExecutor: any SimulatorCommandExecuting
    private let files: IOSSimulatorTimeZoneFiles
    private let pollInterval: Duration
    private let callTimeoutNanoseconds: UInt64
    private let supportHelper: IOSSimulatorGuestHelper

    public init(
        configuration: IOSSimulatorConfiguration,
        commandExecutor: any SimulatorCommandExecuting,
        pollInterval: Duration = .milliseconds(250),
        callTimeoutNanoseconds: UInt64 = 30_000_000_000
    ) {
        xcrunPath = configuration.xcrunPath
        self.commandExecutor = commandExecutor
        files = IOSSimulatorTimeZoneFiles(dataDirectory: configuration.dataDirectory)
        self.pollInterval = pollInterval
        self.callTimeoutNanoseconds = callTimeoutNanoseconds
        supportHelper = IOSSimulatorGuestHelper(
            recipe: Self.supportRecipe,
            configuration: configuration,
            commandExecutor: commandExecutor
        )
    }

    // MARK: - Time zone

    /// The `TZ` new processes get, or nil when none is set (the device follows the Mac's zone).
    public func timeZone(udid: String, timeoutNanoseconds: UInt64? = nil) async throws -> String? {
        let result = try await spawn(udid, ["launchctl", "getenv", "TZ"], timeoutNanoseconds: timeoutNanoseconds)
        // `getenv` of an unset variable prints nothing; launchctl's exit code is not a contract,
        // so a failure without any output is "unset". A failure that says something is real.
        guard result.termination.succeeded else {
            let silent = result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && result.standardError.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            guard silent else { throw Self.failed("read the time zone", result: result) }
            Self.logger.debug(
                "launchctl getenv TZ failed without output; reading it as unset udid=\(udid, privacy: .id) cause=\(Self.reason(result), privacy: .private)"
            )
            return nil
        }
        let value = result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// Sets (or, with nil, clears) the time zone of the processes started from now on, and
    /// records it so a reboot does not lose it. Running processes keep theirs until restarted.
    public func setTimeZone(_ identifier: String?, deviceID: DeviceID) async throws {
        let udid = deviceID.nativeIdentifier
        let arguments = identifier.map { ["launchctl", "setenv", "TZ", $0] } ?? ["launchctl", "unsetenv", "TZ"]
        let result = try await spawn(udid, arguments)
        guard result.termination.succeeded else {
            throw Self.failed("set the time zone", result: result)
        }
        if let identifier {
            try files.save(IOSSimulatorTimeZoneRecord(timeZone: identifier, bootIdentity: nil), for: deviceID)
        } else {
            try files.remove(deviceID)
        }
    }

    /// Puts back the time zone Trail set before this boot. Runs when a Session opens, before
    /// anything launches the app under test. Best effort: a failure is logged and the device
    /// keeps the Mac's zone, which `regional get` then reports as it is.
    public func restoreTimeZone(deviceID: DeviceID, bootIdentity: String) async {
        let record: IOSSimulatorTimeZoneRecord?
        do {
            record = try files.load(deviceID)
        } catch {
            Self.logger.notice(
                "Unreadable time zone record device=\(deviceID.rawValue, privacy: .id) cause=\(error: error)"
            )
            return
        }
        guard let record, record.bootIdentity != bootIdentity else { return }
        let udid = deviceID.nativeIdentifier
        // Runs while a Session opens: a stuck guest must not hold the open for the 30 s calls.
        let timeout = Self.restoreCallTimeoutNanoseconds
        do {
            if try await timeZone(udid: udid, timeoutNanoseconds: timeout) != record.timeZone {
                let result = try await spawn(
                    udid,
                    ["launchctl", "setenv", "TZ", record.timeZone],
                    timeoutNanoseconds: timeout
                )
                guard result.termination.succeeded else {
                    throw Self.failed("restore the time zone", result: result)
                }
                // SpringBoard started before the zone was back; it draws the clock.
                try await restartHomeScreen(
                    udid: udid,
                    returnTimeout: Self.restoreReturnTimeout,
                    callTimeoutNanoseconds: timeout
                )
                Self.logger.info(
                    "Restored time zone device=\(deviceID.rawValue, privacy: .id) zone=\(record.timeZone, privacy: .private)"
                )
            }
            try files.save(
                IOSSimulatorTimeZoneRecord(timeZone: record.timeZone, bootIdentity: bootIdentity),
                for: deviceID
            )
        } catch {
            Self.logger.notice(
                "Could not restore time zone device=\(deviceID.rawValue, privacy: .id) zone=\(record.timeZone, privacy: .private) cause=\(error: error)"
            )
        }
    }

    // MARK: - SpringBoard

    /// Restarts SpringBoard and returns once a new SpringBoard process is running. The apps that
    /// were running end with it.
    public func restartHomeScreen(
        udid: String,
        returnTimeout: Duration = IOSSimulatorRegionalEnvironment.springBoardReturnTimeout,
        callTimeoutNanoseconds: UInt64? = nil
    ) async throws {
        let before = try await springBoardProcessID(udid: udid, timeoutNanoseconds: callTimeoutNanoseconds)
        let result = try await spawn(
            udid,
            ["launchctl", "kickstart", "-k", Self.springBoardTarget],
            timeoutNanoseconds: callTimeoutNanoseconds
        )
        guard result.termination.succeeded else {
            throw Self.failed("restart SpringBoard", result: result)
        }
        let clock = ContinuousClock()
        let deadline = clock.now + returnTimeout
        while true {
            let now = try await springBoardProcessID(udid: udid, timeoutNanoseconds: callTimeoutNanoseconds)
            if let now, now != before { return }
            guard clock.now < deadline else {
                throw TrailError(
                    code: .actionOutcomeUnknown,
                    message: "SpringBoard did not come back after the restart.",
                    retryable: true,
                    details: [.init(key: "deviceId", value: udid)]
                )
            }
            Self.logger.debug(
                "SpringBoard not back yet udid=\(udid, privacy: .id) before=\(before.map(String.init) ?? "none", privacy: .private)"
            )
            try await Task.sleep(for: pollInterval)
        }
    }

    /// The running SpringBoard's pid, nil while it is not running.
    func springBoardProcessID(udid: String, timeoutNanoseconds: UInt64? = nil) async throws -> Int32? {
        let result = try await spawn(
            udid,
            ["launchctl", "print", Self.springBoardTarget],
            timeoutNanoseconds: timeoutNanoseconds
        )
        guard result.termination.succeeded else {
            // Between the kill and the new launch the service can be briefly absent.
            Self.logger.debug(
                "SpringBoard service not printable udid=\(udid, privacy: .id) cause=\(Self.reason(result), privacy: .private)"
            )
            return nil
        }
        return Self.runningProcessID(fromPrint: result.standardOutput)
    }

    /// The `pid = N` of a `launchctl print` whose `state = running`.
    static func runningProcessID(fromPrint output: String) -> Int32? {
        var running = false
        var pid: Int32?
        for line in output.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "state = running" { running = true }
            if pid == nil, trimmed.hasPrefix("pid = ") {
                pid = Int32(trimmed.dropFirst("pid = ".count))
            }
        }
        return running ? pid : nil
    }

    // MARK: - Supported lists

    /// The languages, regions and time zones the device's runtime offers, asked inside the guest (the lists are
    /// the runtime's own Foundation and zone database, not the Mac's). Read once per device (the runtime does not
    /// change while it exists); `nil` when the guest could not answer (logged), so a client falls back to its own
    /// lists instead of an empty menu.
    public func supportedLists(udid: String) async -> IOSSimulatorRegionalSupport? {
        if let cached = Self.supportCache.withLock({ $0[udid] }) { return cached }
        // A guest that could not answer is not asked on every read (each try is a `simctl spawn`, the first a build).
        if let failed = Self.supportFailures.withLock({ $0[udid] }), ContinuousClock.now - failed < .seconds(60) {
            return nil
        }
        let result: IOSSimulatorGuestHelperResult
        do {
            result = try await supportHelper.run(deviceUDID: udid, arguments: [])
        } catch {
            Self.logger.debug("Could not ask the simulator its regional lists udid=\(udid, privacy: .id) cause=\(error: error)")
            Self.supportFailures.withLock { $0[udid] = .now }
            return nil
        }
        guard result.succeeded, let support = IOSSimulatorRegionalSupport(json: result.standardOutput) else {
            Self.logger.debug(
                "The simulator's regional lists did not read udid=\(udid, privacy: .id) exit=\(result.exitCode ?? -1, privacy: .public) stderr=\(result.standardError, privacy: .private)"
            )
            Self.supportFailures.withLock { $0[udid] = .now }
            return nil
        }
        Self.supportCache.withLock { $0[udid] = support }
        return support
    }

    private static let supportCache = Mutex<[String: IOSSimulatorRegionalSupport]>([:])
    private static let supportFailures = Mutex<[String: ContinuousClock.Instant]>([:])

    static let supportRecipe = IOSSimulatorGuestHelperRecipe(
        name: "trail-sim-regional-support",
        source: Bundle.module.url(forResource: "trail-sim-regional-support", withExtension: "m"),
        version: "v1",
        frameworks: ["Foundation"]
    )

    // MARK: - Guest commands

    /// Runs `arguments` inside the guest (`simctl spawn`); a nonzero exit comes back as data.
    /// `timeoutNanoseconds` overrides the default bound for a best-effort caller.
    public func spawn(
        _ udid: String,
        _ arguments: [String],
        timeoutNanoseconds: UInt64? = nil
    ) async throws -> SimulatorCommandResult {
        try await commandExecutor.run(
            SimulatorCommand(
                executable: xcrunPath,
                arguments: ["simctl", "spawn", udid] + arguments,
                outputLimitBytes: 1_024 * 1_024
            ),
            timeoutNanoseconds: timeoutNanoseconds ?? callTimeoutNanoseconds
        )
    }

    public static func failed(_ operation: String, result: SimulatorCommandResult) -> TrailError {
        TrailError(
            code: .hostTransportUnavailable,
            message: "Could not \(operation) in the iOS Simulator.",
            retryable: true,
            details: [.init(key: "cause", value: reason(result))]
        )
    }

    static func reason(_ result: SimulatorCommandResult) -> String {
        let text = result.standardError.isEmpty ? result.standardOutput : result.standardError
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return String(trimmed.prefix(200)) }
        return switch result.termination {
        case let .exited(code): "exited \(code)"
        case let .signaled(signal): "signaled \(signal)"
        }
    }
}
