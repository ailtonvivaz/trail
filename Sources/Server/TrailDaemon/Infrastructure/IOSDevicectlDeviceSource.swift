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

/// `xcrun --find devicectl`, then `xcrun devicectl list devices --json-output <temp file> -q`, through the
/// repo's subprocess executor, each bounded by a timeout.
struct XcrunDevicectlLister: DevicectlDeviceListing {
    private let executor: any SimulatorCommandExecuting
    private let timeoutSeconds: Double
    private let logger = TrailLogger(.daemon, "devicectl-devices")

    /// devicectl refuses a `--timeout` under 5 s (exit 64, measured), so its own bound is 5 s and the
    /// hard bound of each process a little more.
    static let devicectlTimeoutSeconds = 5

    init(executor: any SimulatorCommandExecuting = SubprocessCommandExecutor(), timeoutSeconds: Double = 8) {
        self.executor = executor
        self.timeoutSeconds = timeoutSeconds
    }

    func listDevicesJSON() async throws -> Data? {
        let nanoseconds = UInt64(timeoutSeconds * 1_000_000_000)
        let find = try await executor.run(
            SimulatorCommand(executable: "/usr/bin/xcrun", arguments: ["--find", "devicectl"]),
            timeoutNanoseconds: nanoseconds
        )
        guard case .exited(0) = find.termination else { return nil }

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
        // `--timeout` is devicectl's own discovery wait; the executor timeout is the hard bound.
        let run = try await executor.run(
            SimulatorCommand(
                executable: "/usr/bin/xcrun",
                arguments: [
                    "devicectl", "list", "devices", "--json-output", output.path, "-q",
                    "--timeout", String(Self.devicectlTimeoutSeconds),
                ]
            ),
            timeoutNanoseconds: nanoseconds
        )
        guard case .exited(0) = run.termination else {
            logger.debug(
                "devicectl list devices exited with an error",
                ["termination": .private(String(describing: run.termination)), "stderr": .private(run.standardError)]
            )
            return nil
        }
        return try Data(contentsOf: output)
    }
}
#endif
