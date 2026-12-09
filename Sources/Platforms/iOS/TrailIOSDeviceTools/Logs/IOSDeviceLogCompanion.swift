import Foundation
import Synchronization
import TrailIOSDevice
import TrailRuntime
import TrailTools

/// The passive log companion of the application under test: while a Session generation of a physical
/// iPhone lives, it keeps one `os_trace_relay` stream open, filtered on the device to the application's pid, and feeds
/// the generation's log ring. That is what lets a backfill answer with the lines of the last seconds even when nobody
/// was following (the first backfill after the app crashed, for example).
///
/// It is a companion, not an owner: it reaches the device through a `PassiveSessionAccess` (no lease, never opens or
/// keeps a Session, idle retirement ignores it) and ends with the generation (`.ending`), before the teardown starts.
/// It costs the stream's bandwidth only while the Session lives and only for one process.
///
/// The application is the Session's selected one (`IOSDeviceLogsConnection.selectedApplicationID`); with none,
/// nothing is streamed. Nothing polls: the companion looks the pid up again, with one process read, on
/// - the connection's activity signal (Trail launched, activated, opened a URL or sent input),
/// - the end of the followed process (the termination monitor), and
/// - the end of its own log stream.
/// A relaunch the person does by hand while no Trail action follows is seen at the next one of these.
actor IOSDeviceLogCompanion {
    static let defaultFailureCooldown: TimeInterval = 10

    private let policy: IOSDeviceToolsPolicy
    private let failureCooldown: TimeInterval
    private let now: @Sendable () -> Date

    init(
        policy: IOSDeviceToolsPolicy = .init(),
        failureCooldown: TimeInterval = defaultFailureCooldown,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.policy = policy
        self.failureCooldown = max(0, failureCooldown)
        self.now = now
    }

    /// Follows the generations of one device (the Runtime's `sessionGenerations`) until the stream ends or the task is
    /// cancelled; at the end the companion of the live generation is closed.
    func run(generations: AsyncStream<SessionGenerationEvent>) async {
        var live: (sessionID: String, generation: UInt64, task: Task<Void, Never>)?
        for await event in generations {
            switch event {
            case let .ready(access):
                if let previous = live {
                    previous.task.cancel()
                    await previous.task.value
                }
                let task = Task { await self.follow(access) }
                live = (access.sessionID, access.generation, task)
            case let .ending(sessionID, generation):
                guard let current = live, current.sessionID == sessionID, current.generation == generation else {
                    continue
                }
                current.task.cancel()
                await current.task.value
                live = nil
            }
        }
        if let current = live {
            current.task.cancel()
            await current.task.value
        }
    }

    // MARK: One generation

    /// A value both the device's thread and the companion's loop read and write.
    private final class Cell<Value: Sendable>: Sendable {
        private let lock: Mutex<Value>

        init(_ value: Value) { lock = Mutex(value) }

        var value: Value {
            get { lock.withLock { $0 } }
            set { lock.withLock { $0 = newValue } }
        }
    }

    /// What the generation's borrow shows: the ring, the activity signal and the application under test with its pid.
    private struct Observation: Sendable {
        let ring: IOSDeviceLogRing
        let activity: IOSDeviceActivitySignal
    }

    /// What one generation holds open for the followed process: its log stream, its termination monitor, the ring's
    /// feed, and the end flags set by its own channels.
    private struct Open {
        let applicationID: String
        let pid: UInt32
        let logChannel: any IOSDeviceChannel
        let monitor: (any IOSDeviceChannel)?
        let feed: IOSDeviceLogRing.Feed
        let streamEnded: Cell<Bool>
        let processEnded: Cell<Bool>
    }

    /// Keeps the stream on the selected application's current pid until cancelled; then closes it and ends the feed.
    /// The ring itself belongs to the connection and goes with the generation.
    private func follow(_ access: PassiveSessionAccess) async {
        let deviceID = access.deviceID
        let policy = policy
        let now = now
        let triggers = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observation: Observation
        do {
            observation = try await IOSDeviceToolCall.run(
                access,
                as: (any IOSDeviceLogsConnection).self,
                map: { IOSDeviceLogsErrors.map($0, operation: "log companion", deviceID: deviceID) }
            ) { connection in
                Observation(
                    ring: IOSDeviceLogRing.of(connection, policy: policy, now: now),
                    activity: connection.activity
                )
            }
        } catch {
            IOSDeviceToolsLog.logs.debug(
                "the log companion could not start",
                ["device": .id(deviceID.rawValue), "error.type": .type(of: error), "error": .error(error)]
            )
            return
        }

        // Trail's own actions are one source of triggers; the first reading is another (the app may already run).
        let activityStream = observation.activity.subscribe()
        let forwarder = Task {
            for await _ in activityStream { triggers.continuation.yield() }
            triggers.continuation.finish()
        }
        triggers.continuation.yield()

        var open: Open?
        var lastFailure: (applicationID: String, at: Date)?
        for await _ in triggers.stream {
            var attemptedApplicationID: String?
            do {
                let selected = try await selectedApplicationID(access)
                attemptedApplicationID = selected
                guard let selected else {
                    if let current = open {
                        await close(current, ring: observation.ring, deviceID: deviceID)
                        open = nil
                    }
                    lastFailure = nil
                    continue
                }
                if let current = open {
                    let streamEnded = current.streamEnded.value
                    let processEnded = current.processEnded.value
                    if !streamEnded, !processEnded, current.applicationID == selected {
                        continue
                    }
                    await close(current, ring: observation.ring, deviceID: deviceID)
                    open = nil
                    // A stream the device ended is not reopened at once: a device that ends it every time would make a
                    // loop. The next cue (an action of Trail, the process ending) reads again.
                    if streamEnded && !processEnded && current.applicationID == selected {
                        continue
                    }
                }
                if let lastFailure, lastFailure.applicationID == selected {
                    let elapsed = now().timeIntervalSince(lastFailure.at)
                    if elapsed >= 0, elapsed < failureCooldown {
                        continue
                    }
                }
                let wanted = try await resolvedPID(access, applicationID: selected)
                lastFailure = nil
                if let wanted {
                    open = try await openStreams(
                        applicationID: selected,
                        pid: wanted,
                        access: access,
                        ring: observation.ring,
                        wake: triggers.continuation
                    )
                }
            } catch is CancellationError {
                break
            } catch let error as TrailError where error.code == .sessionStale {
                break
            } catch {
                if let attemptedApplicationID {
                    lastFailure = (applicationID: attemptedApplicationID, at: now())
                }
                IOSDeviceToolsLog.logs.debug(
                    "the log companion could not read the device",
                    ["device": .id(deviceID.rawValue), "error.type": .type(of: error), "error": .error(error)]
                )
            }
        }
        forwarder.cancel()
        triggers.continuation.finish()
        if let current = open { await close(current, ring: observation.ring, deviceID: deviceID) }
    }

    /// Reads the Session's currently selected application locally without touching the device.
    private func selectedApplicationID(_ access: PassiveSessionAccess) async throws -> String? {
        let deviceID = access.deviceID
        return try await IOSDeviceToolCall.run(
            access,
            as: (any IOSDeviceLogsConnection).self,
            map: { IOSDeviceLogsErrors.map($0, operation: "log companion", deviceID: deviceID) }
        ) { connection in
            await connection.selectedApplicationID()
        }
    }

    /// The pid of `applicationID`, nil when it is not running: one process read.
    private func resolvedPID(_ access: PassiveSessionAccess, applicationID: String) async throws -> UInt32? {
        let deviceID = access.deviceID
        return try await IOSDeviceToolCall.run(
            access,
            as: (any IOSDeviceLogsConnection).self,
            map: { IOSDeviceLogsErrors.map($0, operation: "log companion", deviceID: deviceID) }
        ) { connection in
            let services = try connection.deviceServices()
            let apps = try await services.installedApps(includeHidden: true)
            let processes = try await services.runningProcesses()
            return IOSDeviceApplicationProcessResolver.resolve(
                bundleIdentifier: applicationID,
                apps: apps,
                processes: processes
            ).pid
        }
    }

    private func openStreams(
        applicationID: String,
        pid: UInt32,
        access: PassiveSessionAccess,
        ring: IOSDeviceLogRing,
        wake: AsyncStream<Void>.Continuation
    ) async throws -> Open {
        let deviceID = access.deviceID
        let feed = ring.begin(pid: pid)
        let streamEnded = Cell(false)
        let processEnded = Cell(false)
        // The borrow can fail after the device opened a channel (the generation went away meanwhile): the cells let
        // this side close what was opened.
        let openedLog = Cell<(any IOSDeviceChannel)?>(nil)
        let openedMonitor = Cell<(any IOSDeviceChannel)?>(nil)
        do {
            try await IOSDeviceToolCall.run(
                access,
                as: (any IOSDeviceLogsConnection).self,
                map: { IOSDeviceLogsErrors.map($0, operation: "log companion", deviceID: deviceID) }
            ) { connection in
                let logs = try connection.logServices()
                openedLog.value = try await logs.openLogStream(pid: pid) { event in
                    if Self.handle(event, ring: ring, deviceID: deviceID) {
                        streamEnded.value = true
                        wake.yield()
                    }
                }
                // The followed process ending is the cue to look again (a relaunch has a new pid). A device that
                // cannot monitor leaves only the other two cues.
                do {
                    openedMonitor.value = try await connection.deviceServices().openTerminationMonitor(pid: pid) { event in
                        if case .ended = event {
                            processEnded.value = true
                            wake.yield()
                        }
                    }
                } catch {
                    IOSDeviceToolsLog.logs.debug(
                        "the log companion could not watch the process",
                        ["device": .id(deviceID.rawValue), "error.type": .type(of: error), "error": .error(error)]
                    )
                }
            }
            guard let logChannel = openedLog.value else {
                throw IOSDeviceServiceFailure.other("The log stream opened without a channel.")
            }
            return Open(
                applicationID: applicationID,
                pid: pid,
                logChannel: logChannel,
                monitor: openedMonitor.value,
                feed: feed,
                streamEnded: streamEnded,
                processEnded: processEnded
            )
        } catch {
            ring.end(feed)
            if let channel = openedLog.value { await Self.closeChannel(channel, deviceID: deviceID) }
            if let channel = openedMonitor.value { await Self.closeChannel(channel, deviceID: deviceID) }
            throw error
        }
    }

    private func close(_ open: Open, ring: IOSDeviceLogRing, deviceID: DeviceID) async {
        await Self.closeChannel(open.logChannel, deviceID: deviceID)
        if let monitor = open.monitor { await Self.closeChannel(monitor, deviceID: deviceID) }
        // After the channel closed no line arrives: the ring stops counting this process as seen.
        ring.end(open.feed)
    }

    private static func closeChannel(_ channel: any IOSDeviceChannel, deviceID: DeviceID) async {
        do {
            try await channel.close()
        } catch {
            IOSDeviceToolsLog.logs.debug(
                "the log companion channel did not close cleanly",
                ["device": .id(deviceID.rawValue), "error.type": .type(of: error), "error": .error(error)]
            )
        }
    }

    /// Runs on the generation's thread: decodes and keeps, never blocks. Returns true when the stream ended. A line
    /// that cannot be decoded is logged without its text.
    private static func handle(_ event: IOSDeviceChannelEvent, ring: IOSDeviceLogRing, deviceID: DeviceID) -> Bool {
        switch event {
        case let .element(data):
            do {
                ring.append(batch: try IOSDeviceLogBatch.decode(data))
            } catch {
                IOSDeviceToolsLog.logs.debug(
                    "a log companion batch could not be decoded",
                    ["device": .id(deviceID.rawValue), "error.type": .type(of: error), "error": .error(error)]
                )
            }
            return false
        case let .ended(failure):
            IOSDeviceToolsLog.logs.debug(
                "the log companion stream ended",
                ["device": .id(deviceID.rawValue), "failure": .private(failure?.message ?? "closed")]
            )
            return true
        case let .issue(detail):
            IOSDeviceToolsLog.logs.debug("log companion channel issue", ["detail": .private(detail)])
            return false
        }
    }
}

extension IOSDeviceToolsProvider: SessionGenerationCompanion {
    public func runCompanion(generations: AsyncStream<SessionGenerationEvent>) async {
        await runLogCompanion(generations: generations)
    }

    /// Runs the log companion of one physical iPhone until `generations` (the Runtime's `sessionGenerations` of that
    /// device) ends or the task is cancelled. Whoever owns the device's lifetime in the daemon starts it beside the
    /// crash monitor, one task per `ios-device`; it creates no Session and holds no lease.
    public func runLogCompanion(generations: AsyncStream<SessionGenerationEvent>) async {
        await IOSDeviceLogCompanion(policy: policy, now: now).run(generations: generations)
    }
}
