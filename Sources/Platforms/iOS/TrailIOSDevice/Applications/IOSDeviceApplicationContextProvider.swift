import Foundation
import Synchronization
import TrailLogging
import TrailRuntime

/// The application in front on a physical iPhone, from the device's own process list.
///
/// The device pushes no foreground event, so `observe()` reads the instruments `deviceinfo` process list
/// (`foregroundRunning`, ~0.7 s for ~600 processes) and yields only a change. The cadence follows what happens
/// (poll audit P2, B25): while a client watches the context (`ApplicationContextDemand`) it is read every
/// `pollInterval` (2 s), as before, so a change made on the phone shows at once. Unwatched, the delay doubles while
/// nothing changes up to `maximumPollInterval` (30 s), and an action of Trail or a lock change brings it back to 2 s:
/// what Trail caused is seen as fast as before, and a phone nobody looks at is read twice a minute, not every 2 s.
/// Readings go through the generation's shared reader (`IOSDeviceSharedReads`), so a heartbeat, a launch's
/// confirmation or the accessibility pid lookup that asks at the same time shares the reading. System UI
/// services (the keyboard, the accessibility UI server) report the flag too, so the foreground application is an
/// application process with the flag whose executable lives in the bundle of a Home Screen app (the non-hidden
/// installed list). With none, the Home Screen is in front (SpringBoard, as the Simulator reports it).
///
/// The installed list (path to bundle identifier) is cached and read again only when a foreground application
/// process shows up that the cache does not explain; a process that still does not match after the read (a system
/// service) is remembered by pid so it does not cost a read per poll.
actor IOSDeviceApplicationContextProvider {
    static let logger = TrailLogger(.ios, "device-application-context")
    static let springBoardBundleIdentifier = "com.apple.springboard"
    static let defaultPollInterval: Duration = .seconds(2)
    static let defaultMaximumPollInterval: Duration = .seconds(30)

    private let services: any IOSDeviceServices
    private let deviceID: DeviceID
    private let udid: String
    private let clock: any RuntimeClock
    private let generation: UInt64
    private let pollInterval: Duration
    private let maximumPollInterval: Duration
    private let wakeUps: @Sendable () -> [AsyncStream<Void>]
    private let generationAlive: @Sendable () -> Bool
    private var sequence: UInt64 = 0
    private var demand: ApplicationContextDemand?
    private var installed: [IOSDeviceInstalledApp]?
    /// Foreground application processes a fresh installed list did not explain.
    private var unmatchedPIDs: Set<UInt32> = []

    init(
        services: any IOSDeviceServices,
        deviceID: DeviceID,
        udid: String,
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        generation: UInt64 = 1,
        pollInterval: Duration = IOSDeviceApplicationContextProvider.defaultPollInterval,
        maximumPollInterval: Duration = IOSDeviceApplicationContextProvider.defaultMaximumPollInterval,
        generationAlive: @escaping @Sendable () -> Bool = { true },
        wakeUps: @escaping @Sendable () -> [AsyncStream<Void>] = { [] }
    ) {
        self.services = services
        self.deviceID = deviceID
        self.udid = udid
        self.clock = clock
        self.generation = generation
        self.pollInterval = pollInterval
        self.maximumPollInterval = max(pollInterval, maximumPollInterval)
        self.wakeUps = wakeUps
        self.generationAlive = generationAlive
    }

    // MARK: Connection surface

    func use(_ demand: ApplicationContextDemand) {
        self.demand = demand
    }

    private func isWatched() -> Bool {
        demand?.isWatched ?? false
    }

    func reconcile() async throws -> ApplicationContextObservation {
        let reading = try await read()
        return try nextObservation(reading)
    }

    func observe() -> ApplicationContextObservationStream {
        ApplicationContextObservationStream { continuation in
            let udid = udid
            let latch = IOSDeviceWakeLatch()
            let forwarders = (wakeUps() + [demand?.changes()].compactMap { $0 }).map { stream in
                Task {
                    for await _ in stream { latch.signal() }
                }
            }
            let clock = clock
            let pollInterval = pollInterval
            let initial = Self.nanoseconds(pollInterval)
            let ceiling = Self.nanoseconds(maximumPollInterval)
            let task = Task { [weak self] in
                var backoff = RetryBackoff(initialNanoseconds: initial, ceilingNanoseconds: ceiling)
                var last: Reading?
                defer { forwarders.forEach { $0.cancel() } }
                do {
                    while !Task.isCancelled {
                        guard let self else { break }
                        let reading = try await self.read()
                        if reading != last {
                            last = reading
                            backoff.reset()
                            continuation.yield(try await self.nextObservation(reading))
                        }
                        if await self.isWatched() { backoff.reset() }
                        let delay = backoff.next(random: 0)
                        if try await latch.wait(nanoseconds: delay, clock: clock) {
                            // Trail acted or the lock changed: read soon, at the shortest cadence.
                            backoff.reset()
                            try await clock.sleep(for: pollInterval)
                            _ = backoff.next(random: 0)
                        }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    Self.logger.debug(
                        "physical device foreground poll ended",
                        ["device": .id(udid), "error.type": .type(of: error), "error": .error(error)]
                    )
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    private static func nanoseconds(_ duration: Duration) -> UInt64 {
        let components = duration.components
        return UInt64(max(0, components.seconds)) &* 1_000_000_000 &+ UInt64(max(0, components.attoseconds / 1_000_000_000))
    }

    // MARK: Reading

    /// What the device shows: the applications in front (the focused one first), none = Home; and every Home
    /// Screen app with a live process, in front or not (the list is the whole process table, so an app missing
    /// from it does not run: an app killed from the App Switcher reads not running, not background).
    struct Reading: Sendable, Hashable {
        let foreground: [String]
        let running: Set<String>
    }

    /// The foreground and the running applications among `processes`, with `unexplained` the application
    /// processes no app in `apps` owns. Pure, so the mapping is testable.
    static func resolve(
        processes: [IOSDeviceForegroundProcess],
        apps: [IOSDeviceInstalledApp]
    ) -> (foreground: [String], running: Set<String>, unexplained: [UInt32]) {
        var foreground: [String] = []
        var running: Set<String> = []
        var unexplained: [UInt32] = []
        for process in processes where process.isApplication {
            let owner = apps.first {
                !$0.isHidden && IOSDeviceApplicationMapper.isProcess(executable: process.realAppName, inBundleAt: $0.path)
            }
            guard let owner else {
                unexplained.append(process.pid)
                continue
            }
            running.insert(owner.bundleIdentifier)
            if process.foregroundRunning == true, !foreground.contains(owner.bundleIdentifier) {
                foreground.append(owner.bundleIdentifier)
            }
        }
        return (foreground, running, unexplained)
    }

    private func read() async throws -> Reading {
        let processes = try await call { try await self.services.foregroundProcesses() }
        let livePIDs = Set(processes.map(\.pid))
        unmatchedPIDs.formIntersection(livePIDs)

        var resolved = Self.resolve(processes: processes, apps: installed ?? [])
        if resolved.unexplained.contains(where: { !unmatchedPIDs.contains($0) }) {
            let apps = try await call { try await self.services.installedApps(includeHidden: false) }
            installed = apps
            resolved = Self.resolve(processes: processes, apps: apps)
            unmatchedPIDs.formUnion(resolved.unexplained)
        }
        return Reading(foreground: resolved.foreground, running: resolved.running)
    }

    private func nextObservation(_ reading: Reading) throws -> ApplicationContextObservation {
        sequence &+= 1
        let surface: ApplicationSurface = reading.foreground.first.map { .application($0) } ?? .home
        return try ApplicationContextObservation(
            surface: surface,
            visibleApplicationIDs: reading.foreground,
            runState: ApplicationRunState(running: reading.running, complete: true),
            homeApplicationID: Self.springBoardBundleIdentifier,
            generation: generation,
            sequence: sequence,
            observedAtMonotonicNanoseconds: clock.now()
        )
    }

    private func call<Value: Sendable>(_ body: @Sendable () async throws -> Value) async throws -> Value {
        do {
            return try await body()
        } catch let failure as IOSDeviceServiceFailure {
            Self.logger.debug(
                "physical device foreground read failed",
                ["device": .id(udid), "error": .error(failure)]
            )
            throw IOSDeviceFailureContainment.trailError(
                failure, kind: .read, deviceID: deviceID, generationAlive: generationAlive()
            )
        }
    }
}

/// A wake-up that is never lost: `signal()` before `wait` makes the next `wait` return at once.
final class IOSDeviceWakeLatch: Sendable {
    private struct State {
        var pending = false
        var waiter: (id: UInt64, continuation: CheckedContinuation<Void, Never>)?
        var nextID: UInt64 = 0
    }

    private let state = Mutex(State())

    /// Always leaves the wake-up pending; the wait that returns true for it clears it. A waiter resumed while its
    /// wait was already ending (the timeout won the race) leaves it for the next wait, so it is never lost.
    func signal() {
        let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
            state.pending = true
            defer { state.waiter = nil }
            return state.waiter?.continuation
        }
        waiter?.resume()
    }

    /// Waits up to `nanoseconds` on `clock`; true when a signal ended the wait.
    func wait(nanoseconds: UInt64, clock: any RuntimeClock) async throws -> Bool {
        if state.withLock({ state in defer { state.pending = false }; return state.pending }) { return true }
        let woke = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                do {
                    try await clock.sleep(untilMonotonicNanoseconds: runtimeDeadlineAfter(nanoseconds, clock: clock))
                } catch is CancellationError {
                    // The signal won, or the observation ended.
                } catch {
                    IOSDeviceApplicationContextProvider.logger.debug(
                        "foreground poll pause failed", ["error.type": .type(of: error), "error": .error(error)]
                    )
                }
                return false
            }
            group.addTask { await self.awaitSignal() }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        try Task.checkCancellation()
        return woke
    }

    private func awaitSignal() async -> Bool {
        let id = state.withLock { state -> UInt64 in
            state.nextID &+= 1
            return state.nextID
        }
        var signalled = false
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow = state.withLock { state -> Bool in
                    if state.pending || Task.isCancelled {
                        let wasPending = state.pending
                        state.pending = false
                        signalled = wasPending
                        return true
                    }
                    state.waiter = (id, continuation)
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
                guard let waiter = state.waiter, waiter.id == id else { return nil }
                state.waiter = nil
                return waiter.continuation
            }
            waiter?.resume()
        }
        guard !Task.isCancelled || signalled else { return false }
        state.withLock { $0.pending = false }
        return true
    }
}

private func runtimeDeadlineAfter(_ nanoseconds: UInt64, clock: any RuntimeClock) -> UInt64 {
    let (deadline, overflow) = clock.now().addingReportingOverflow(nanoseconds)
    return overflow ? UInt64.max : deadline
}
