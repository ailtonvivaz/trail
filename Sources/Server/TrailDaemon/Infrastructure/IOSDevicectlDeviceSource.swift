import Foundation
import TrailRuntime

/// Runs `xcrun devicectl list devices` and hands back its JSON, or `nil` when `devicectl` is not there.
protocol DevicectlDeviceListing: Sendable {
    func listDevicesJSON() async throws -> Data?
}

/// UDIDs of the iPhones and iPads this Mac is paired with, from CoreDevice (`devicectl`, Xcode only).
///
/// B31 source: a Bonjour advert carries no UDID, so discovery needs candidates, and CoreDevice knows
/// every paired device of the user even in a fresh data folder. Used through the `knownUDIDs` closure of
/// `IOSNetworkDiscovery`; the discovery module does not know about it.
///
/// The call costs about a second, so it is throttled to one per `minimumInterval` (60 s) whatever the
/// outcome, and the last answer is served in between. The discovery actor awaits the closure, so the
/// listing is also bounded by the lister's own timeout. Failures are logged at debug and become the cached
/// (empty) answer, never an error for discovery.
actor IOSDevicectlDeviceSource {
    static let defaultMinimumInterval: TimeInterval = 60

    private let lister: any DevicectlDeviceListing
    private let minimumInterval: TimeInterval
    private let now: @Sendable () -> Date
    private let logger: TrailLogger
    private var lastAttempt: Date?
    private var cached: [String] = []

    init(
        lister: any DevicectlDeviceListing,
        minimumInterval: TimeInterval = IOSDevicectlDeviceSource.defaultMinimumInterval,
        now: @escaping @Sendable () -> Date = { Date() },
        logger: TrailLogger = TrailLogger(.daemon, "devicectl-devices")
    ) {
        self.lister = lister
        self.minimumInterval = minimumInterval
        self.now = now
        self.logger = logger
    }

    func pairedUDIDs() async -> [String] {
        let current = now()
        if let lastAttempt, current.timeIntervalSince(lastAttempt) < minimumInterval {
            return cached
        }
        // Stamped before the await: a second caller while this one runs gets the cache, not a second process.
        lastAttempt = current
        do {
            guard let json = try await lister.listDevicesJSON() else {
                logger.debug("devicectl gave no device list; no CoreDevice candidates")
                cached = []
                return cached
            }
            cached = try Self.pairedIOSUDIDs(in: json)
            logger.debug("devicectl listed paired iOS devices", ["count": .public(cached.count)])
        } catch {
            logger.debug("devicectl device list failed; no CoreDevice candidates", ["reason": .error(error)])
            cached = []
        }
        return cached
    }

    /// `result.devices[]`: `hardwareProperties.udid` of the entries whose `hardwareProperties.platform` is `iOS`
    /// (iPadOS reports `iOS`) and `connectionProperties.pairingState` is `paired`. The `properties.*` dictionary
    /// is the non-deprecated spelling; it is read first and the deprecated keys are the fallback.
    static func pairedIOSUDIDs(in json: Data) throws -> [String] {
        let document = try JSONDecoder().decode(Document.self, from: json)
        var seen = Set<String>()
        var result: [String] = []
        for device in document.result.devices {
            let hardware = device.properties?.hardware ?? device.hardwareProperties
            let connection = device.properties?.connection ?? device.connectionProperties
            guard hardware?.platform == "iOS", connection?.pairingState == "paired",
                  let udid = hardware?.udid, !udid.isEmpty, seen.insert(udid).inserted
            else { continue }
            result.append(udid)
        }
        return result
    }

    private struct Document: Decodable {
        struct Result: Decodable { let devices: [Device] }
        struct Device: Decodable {
            struct Hardware: Decodable { let platform: String?; let udid: String? }
            struct Connection: Decodable { let pairingState: String? }
            struct Properties: Decodable {
                let hardware: Hardware?
                let connection: Connection?
            }
            let hardwareProperties: Hardware?
            let connectionProperties: Connection?
            let properties: Properties?
        }
        let result: Result
    }
}

#if canImport(TrailIOSSimulator)
import TrailIOSSimulator

/// Finds and runs Xcode's `devicectl` (`xcrun --find devicectl`, then `xcrun devicectl <arguments> --json-output
/// <temp file>`) through the repo's subprocess executor. The one place that knows how; the device list and the app
/// install both use it.
struct XcrunDevicectl: Sendable {
    /// How a `devicectl` command ended and what it wrote.
    struct Output: Sendable {
        let termination: SimulatorCommandTermination
        /// The `--json-output` file, when the command wrote one (a failure may write it too).
        let json: Data?
        let standardError: String
    }

    private let executor: any SimulatorCommandExecuting
    private let logger = TrailLogger(.daemon, "devicectl")

    init(executor: any SimulatorCommandExecuting = SubprocessCommandExecutor()) {
        self.executor = executor
    }

    /// Whether `devicectl` is there (Xcode installed), bounded by `timeoutSeconds`.
    func isAvailable(timeoutSeconds: Double) async throws -> Bool {
        let find = try await executor.run(
            SimulatorCommand(executable: "/usr/bin/xcrun", arguments: ["--find", "devicectl"]),
            timeoutNanoseconds: Self.nanoseconds(timeoutSeconds)
        )
        return find.termination.succeeded
    }

    /// Runs `devicectl <arguments> --json-output <temp file>`, no shell, and removes the file whatever happens.
    /// `timeoutSeconds` is the hard bound of the process.
    func run(_ arguments: [String], timeoutSeconds: Double) async throws -> Output {
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-devicectl-\(UUID().uuidString).json", isDirectory: false)
        defer {
            do {
                if FileManager.default.fileExists(atPath: output.path) {
                    try FileManager.default.removeItem(at: output)
                }
            } catch {
                logger.debug("devicectl output file could not be removed", ["reason": .error(error)])
            }
        }
        let run = try await executor.run(
            SimulatorCommand(
                executable: "/usr/bin/xcrun",
                arguments: ["devicectl"] + arguments + ["--json-output", output.path]
            ),
            timeoutNanoseconds: Self.nanoseconds(timeoutSeconds)
        )
        var json: Data?
        if FileManager.default.fileExists(atPath: output.path) {
            do {
                json = try Data(contentsOf: output)
            } catch {
                logger.debug("devicectl output file could not be read", ["reason": .error(error)])
            }
        }
        return Output(termination: run.termination, json: json, standardError: run.standardError)
    }

    private static func nanoseconds(_ seconds: Double) -> UInt64 {
        UInt64(seconds * 1_000_000_000)
    }
}

/// `devicectl list devices`, bounded by a timeout.
struct XcrunDevicectlLister: DevicectlDeviceListing {
    private let devicectl: XcrunDevicectl
    private let timeoutSeconds: Double
    private let logger = TrailLogger(.daemon, "devicectl-devices")

    /// devicectl refuses a `--timeout` under 5 s (exit 64, measured), so its own bound is 5 s and the
    /// hard bound of each process a little more.
    static let devicectlTimeoutSeconds = 5

    init(executor: any SimulatorCommandExecuting = SubprocessCommandExecutor(), timeoutSeconds: Double = 8) {
        devicectl = XcrunDevicectl(executor: executor)
        self.timeoutSeconds = timeoutSeconds
    }

    func listDevicesJSON() async throws -> Data? {
        guard try await devicectl.isAvailable(timeoutSeconds: timeoutSeconds) else { return nil }
        // `--timeout` is devicectl's own discovery wait; the executor timeout is the hard bound.
        let run = try await devicectl.run(
            ["list", "devices", "-q", "--timeout", String(Self.devicectlTimeoutSeconds)],
            timeoutSeconds: timeoutSeconds
        )
        guard run.termination.succeeded else {
            logger.debug(
                "devicectl list devices exited with an error",
                ["termination": .private(String(describing: run.termination)), "stderr": .private(run.standardError)]
            )
            return nil
        }
        guard let json = run.json else {
            logger.debug("devicectl list devices wrote no output file")
            return nil
        }
        return json
    }
}
#endif
