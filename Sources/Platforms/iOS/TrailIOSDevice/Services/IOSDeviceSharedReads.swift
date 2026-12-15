import Foundation
import TrailIOSShared
import Synchronization
import TrailLogging

/// The one reader of a generation's large device tables: the process list (`listprocesses`, appservice), the process
/// list with the foreground flag (instruments `deviceinfo`) and the installed apps (installation proxy). Every other
/// operation goes straight to the generation.
///
/// Several consumers read the same tables on their own (the application context, the crash watch, the log
/// companion, the accessibility pid lookup, the application operations), and each reading costs the phone ~0.7 s
/// for ~600 processes. Bug B25 (the tunnel dropping in a loop after `list apps` and `foreground processes` timed
/// out) is the cost of those readings piling up on one service. Here a reading that is already running is shared: whoever asks while it runs gets the same answer, and
/// the device is read once. Nothing is cached past the reading. A reading that began before Trail last changed the
/// device (launch, signal, install, uninstall) is never joined: an answer can be older than the call, never older
/// than Trail's own last action.
///
/// Every reading is counted and logged (debug) with its kind, duration, size and the generation's running total,
/// so a measurement counts readings and not only tunnel drops.
///
/// A change in the set of application processes seen by a foreground reading is signalled
/// (`applicationProcessChanges`): an app opened by a tap shows there, and the crash watch re-reads on it instead of
/// re-reading on every input.
public final class IOSDeviceSharedReads: IOSDeviceServices {
    static let logger = TrailLogger(.ios, "device-reads")

    /// The kinds of shared reading.
    enum Kind: Sendable, Hashable {
        case processes
        case foregroundProcesses
        case installedApps
        case installedAppsWithHidden

        var logText: StaticString {
            switch self {
            case .processes: "processes"
            case .foregroundProcesses: "foregroundProcesses"
            case .installedApps: "installedApps"
            case .installedAppsWithHidden: "installedAppsWithHidden"
            }
        }
    }

    /// The generation's own services; operations that are not shared, and casts to other service protocols
    /// (`IOSCoreDeviceInvoking`), go to it (`IOSDeviceSharedReads.base(of:)`).
    public let base: any IOSDeviceServices
    private let udid: String
    private let processes = IOSDeviceSingleFlight<[IOSDeviceProcess]>()
    private let foreground = IOSDeviceSingleFlight<[IOSDeviceForegroundProcess]>()
    private let installed = IOSDeviceSingleFlight<[IOSDeviceInstalledApp]>()
    private let installedWithHidden = IOSDeviceSingleFlight<[IOSDeviceInstalledApp]>()
    private let counts = Mutex<[Kind: UInt64]>([:])
    /// Bumped when one of Trail's changes to the device ends; a reading started before it is not shared after it.
    private let changeEpoch = Mutex<UInt64>(0)
    private let lastApplicationPIDs = Mutex<Set<UInt32>?>(nil)
    private let applicationProcessSignal = IOSSignalBroadcast()

    public init(base: any IOSDeviceServices, udid: String) {
        self.base = base
        self.udid = udid
    }

    /// The generation's services under `services`, for a cast to another service protocol.
    public static func base(of services: any IOSDeviceServices) -> any IOSDeviceServices {
        (services as? IOSDeviceSharedReads)?.base ?? services
    }

    /// Signals when a foreground reading lists a different set of application processes than the one before it.
    public func applicationProcessChanges() -> AsyncStream<Void> {
        applicationProcessSignal.subscribe()
    }

    /// Ends every subscriber of `applicationProcessChanges` (the generation went away).
    public func finish() {
        applicationProcessSignal.finish()
    }

    /// How many readings of each kind reached the device in this generation.
    func readCount(_ kind: Kind) -> UInt64 {
        counts.withLock { $0[kind] ?? 0 }
    }

    // MARK: Shared readings

    public func runningProcesses() async throws -> [IOSDeviceProcess] {
        try await shared(.processes, processes) { try await self.base.runningProcesses() }
    }

    public func foregroundProcesses() async throws -> [IOSDeviceForegroundProcess] {
        let list = try await shared(.foregroundProcesses, foreground) { try await self.base.foregroundProcesses() }
        noteApplicationProcesses(list)
        return list
    }

    public func installedApps(includeHidden: Bool) async throws -> [IOSDeviceInstalledApp] {
        if includeHidden {
            return try await shared(.installedAppsWithHidden, installedWithHidden) {
                try await self.base.installedApps(includeHidden: true)
            }
        }
        return try await shared(.installedApps, installed) { try await self.base.installedApps(includeHidden: false) }
    }

    private func shared<Value: Sendable & Collection>(
        _ kind: Kind,
        _ flight: IOSDeviceSingleFlight<Value>,
        _ read: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let udid = udid
        let epoch = changeEpoch.withLock { $0 }
        let (value, _) = try await flight.run(epoch: epoch) { [self] in
            let clock = ContinuousClock()
            let started = clock.now
            do {
                let value = try await read()
                let total = self.counts.withLock { counts -> UInt64 in
                    counts[kind, default: 0] &+= 1
                    return counts[kind] ?? 0
                }
                Self.logger.debug("device table read", [
                    "device": .id(udid),
                    "kind": .public(kind.logText),
                    "ms": .public(Self.milliseconds(started.duration(to: clock.now))),
                    "items": .public(value.count),
                    "reads": .public(Int(total)),
                ])
                return value
            } catch {
                self.counts.withLock { $0[kind, default: 0] &+= 1 }
                Self.logger.debug("device table read failed", [
                    "device": .id(udid),
                    "kind": .public(kind.logText),
                    "ms": .public(Self.milliseconds(started.duration(to: clock.now))),
                    "error.type": .type(of: error),
                    "error": .error(error),
                ])
                throw error
            }
        }
        return value
    }

    private func changed() {
        changeEpoch.withLock { $0 &+= 1 }
    }

    private func noteApplicationProcesses(_ list: [IOSDeviceForegroundProcess]) {
        let pids = Set(list.lazy.filter(\.isApplication).map(\.pid))
        let changed = lastApplicationPIDs.withLock { last -> Bool in
            defer { last = pids }
            guard let previous = last else { return false }
            return previous != pids
        }
        if changed { applicationProcessSignal.signal() }
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000)
    }

    // MARK: Straight to the generation

    public func launchApp(
        bundleIdentifier: String,
        arguments: [String],
        environment: [String: String],
        terminateExisting: Bool
    ) async throws -> IOSDeviceLaunchedProcess {
        defer { changed() }
        return try await base.launchApp(
            bundleIdentifier: bundleIdentifier,
            arguments: arguments,
            environment: environment,
            terminateExisting: terminateExisting
        )
    }

    public func signalProcess(pid: UInt32, signal: IOSDeviceSignal) async throws -> IOSDeviceSignalDelivery {
        defer { changed() }
        return try await base.signalProcess(pid: pid, signal: signal)
    }

    public func uninstallApp(bundleIdentifier: String) async throws {
        defer { changed() }
        try await base.uninstallApp(bundleIdentifier: bundleIdentifier)
    }

    public func installApp(at url: URL) async throws {
        defer { changed() }
        try await base.installApp(at: url)
    }

    public func appDetails(bundleIdentifier: String) async throws -> IOSDeviceAppDetails {
        try await base.appDetails(bundleIdentifier: bundleIdentifier)
    }

    public func appIcon(bundleIdentifier: String, side: Int) async throws -> IOSDeviceAppIcon {
        try await base.appIcon(bundleIdentifier: bundleIdentifier, side: side)
    }

    public func listFiles(domain: IOSDeviceFileDomain, path: String) async throws -> [String] {
        try await base.listFiles(domain: domain, path: path)
    }

    public func pullFile(domain: IOSDeviceFileDomain, path: String, to destination: URL) async throws -> Int {
        try await base.pullFile(domain: domain, path: path, to: destination)
    }

    public func openTerminationMonitor(
        pid: UInt32,
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel {
        try await base.openTerminationMonitor(pid: pid, events: events)
    }

    public func openNotifications(
        _ names: [String],
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel {
        try await base.openNotifications(names, events: events)
    }

    public func openRegionalWatch(
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel {
        try await base.openRegionalWatch(events: events)
    }
}

/// One reading at a time: a caller that arrives while a reading runs waits for that one instead of starting
/// another. The reading runs in its own task, so a caller that is cancelled does not cancel it for the others.
final class IOSDeviceSingleFlight<Value: Sendable>: Sendable {
    private struct Flight {
        let id: UInt64
        let epoch: UInt64
        let task: Task<Value, any Error>
    }

    private struct State {
        var current: Flight?
        var nextID: UInt64 = 0
        var joinedCallers = 0
    }

    private let state = Mutex(State())

    /// The value of the running reading of the same `epoch`, or of a new one started with `read`; `joined` is true
    /// when the caller shared a reading someone else started. A running reading of an older epoch keeps running for
    /// its own callers, and a new one takes its place.
    func run(
        epoch: UInt64 = 0,
        _ read: @escaping @Sendable () async throws -> Value
    ) async throws -> (value: Value, joined: Bool) {
        let (task, joined) = state.withLock { state -> (Task<Value, any Error>, Bool) in
            if let current = state.current, current.epoch == epoch {
                state.joinedCallers += 1
                return (current.task, true)
            }
            state.nextID &+= 1
            let id = state.nextID
            let task = Task<Value, any Error> { [weak self] in
                defer { self?.finished(id) }
                return try await read()
            }
            state.current = Flight(id: id, epoch: epoch, task: task)
            return (task, false)
        }
        return (try await task.value, joined)
    }

    /// Internal observation seam for deterministic tests: how many callers shared a reading
    /// someone else started. Deliberately unavailable outside this module.
    func joinedCallersForTesting() -> Int {
        state.withLock { $0.joinedCallers }
    }

    private func finished(_ id: UInt64) {
        state.withLock { state in
            if state.current?.id == id { state.current = nil }
        }
    }
}
