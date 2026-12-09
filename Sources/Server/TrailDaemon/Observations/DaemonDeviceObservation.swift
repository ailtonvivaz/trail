import Foundation
import Synchronization
import TrailRuntime

struct DaemonDeviceObservationSubscription: Sendable {
    let initial: DeviceDiscoverySnapshot
    let updates: AsyncStream<DeviceDiscoverySnapshot>
    private let closeOperation: @Sendable () async -> Void

    init(
        initial: DeviceDiscoverySnapshot,
        updates: AsyncStream<DeviceDiscoverySnapshot>,
        close: @escaping @Sendable () async -> Void
    ) {
        self.initial = initial
        self.updates = updates
        closeOperation = close
    }

    func close() async {
        await closeOperation()
    }
}

/// The host's own signals that the device catalog may have changed: a write to the CoreSimulator
/// device set, a line from adb's `host:track-devices-l`. Each `open()` starts its own watch; the
/// stream ends (and the watch stops) when its consumer drops it.
struct DaemonDeviceCatalogChanges: Sendable {
    let open: @Sendable () -> AsyncStream<Void>

    init(open: @escaping @Sendable () -> AsyncStream<Void>) {
        self.open = open
    }

    /// No host signal: only Session phases and the safety interval re-read the catalog.
    static let noHostSignals = DaemonDeviceCatalogChanges {
        AsyncStream { $0.finish() }
    }

    /// Every source's signals in one stream, latest-only; it ends when all sources have ended.
    static func merging(_ sources: [DaemonDeviceCatalogChanges]) -> DaemonDeviceCatalogChanges {
        DaemonDeviceCatalogChanges {
            let (merged, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let streams = sources.map { $0.open() }
            let relay = Task {
                await withTaskGroup(of: Void.self) { group in
                    for stream in streams {
                        group.addTask {
                            for await _ in stream { continuation.yield() }
                        }
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in relay.cancel() }
            return merged
        }
    }
}

/// Pushes the device catalog whenever a device appears, leaves, or changes state, wherever the
/// change came from: Trail itself, another client, `simctl`, Xcode or `adb`. Discovery runs
/// once on open, then only when something says the catalog may have changed: a host signal
/// (`DaemonDeviceCatalogChanges`) or a Session changing phase. A burst of signals (a boot
/// rewrites several plists) settles into one discovery. A long safety interval re-reads anyway,
/// for a change no signal reported (a watch that missed an event, an adb server that is down).
struct DaemonDeviceObservationSource: Sendable {
    struct Timing: Sendable {
        /// How long a signal waits for the rest of its burst before discovery runs.
        var settleNanoseconds: UInt64 = 150_000_000
        /// Discovery runs at least this often with no signal at all.
        var safetyRereadNanoseconds: UInt64 = 30_000_000_000
    }

    private static let logger = TrailLogger(.daemon, "device-observation")

    private let read: @Sendable () async -> DeviceDiscoverySnapshot
    private let catalogChanges: DaemonDeviceCatalogChanges
    private let signalSink: DaemonSessionObservationSignalSink
    private let timing: Timing
    private let clock: any RuntimeClock

    init(
        read: @escaping @Sendable () async -> DeviceDiscoverySnapshot,
        catalogChanges: DaemonDeviceCatalogChanges,
        signalSink: DaemonSessionObservationSignalSink,
        timing: Timing = Timing(),
        clock: any RuntimeClock = ContinuousRuntimeClock()
    ) {
        self.read = read
        self.catalogChanges = catalogChanges
        self.signalSink = signalSink
        self.timing = timing
        self.clock = clock
    }

    func open() async -> DaemonDeviceObservationSubscription {
        // Only a Session changing phase can change what the catalog says of a device. A lease or a
        // claim is taken and released by every operation: reading them as "the catalog may have
        // changed" ran a whole discovery (`simctl list`, `adb devices`, `emulator -list-avds`)
        // per operation (148 discoveries in a 90 s benchmark).
        let lifecycle = signalSink.signals(where: Self.mayChangeCatalog)
        // The watches start before the first read, so a change while it runs is not lost.
        let hostChanges = catalogChanges.open()
        let initial = await read()
        let (updates, continuation) = AsyncStream<DeviceDiscoverySnapshot>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        let pending = DaemonDeviceCatalogPendingRead()
        let safety = Duration.nanoseconds(Int64(clamping: timing.safetyRereadNanoseconds))
        let clock = self.clock
        let relays = [
            Task {
                while !Task.isCancelled {
                    do {
                        try await clock.sleep(for: safety)
                    } catch is CancellationError {
                        break // Cancelled: the subscription closed.
                    } catch {
                        Self.logger.debug(
                            "Device observation safety sleep failed; stopping safety re-reads",
                            ["error.type": .type(of: error)]
                        )
                        break
                    }
                    pending.request()
                }
            },
            Task {
                for await _ in lifecycle { pending.request() }
            },
            Task {
                for await _ in hostChanges { pending.request() }
            },
        ]
        let read = self.read
        let settle = Duration.nanoseconds(Int64(clamping: timing.settleNanoseconds))
        let task = Task {
            var previous = Self.observable(initial)
            for await _ in pending.wakeups {
                guard !Task.isCancelled else { break }
                // The rest of the burst lands while this waits and asks for nothing more: the
                // request is still pending until it is taken below.
                do {
                    try await clock.sleep(for: settle)
                } catch is CancellationError {
                    break // Cancelled: the subscription closed.
                } catch {
                    Self.logger.debug(
                        "Device observation settle sleep failed; stopping observation loop",
                        ["error.type": .type(of: error)]
                    )
                    break
                }
                pending.take()
                let snapshot = await read()
                let observable = Self.observable(snapshot)
                guard observable != previous else { continue }
                previous = observable
                if case .terminated = continuation.yield(snapshot) { break }
            }
            continuation.finish()
        }
        return DaemonDeviceObservationSubscription(
            initial: initial,
            updates: updates,
            close: {
                relays.forEach { $0.cancel() }
                task.cancel()
                pending.finish()
                _ = await task.result
            }
        )
    }

    static func mayChangeCatalog(_ transition: RuntimeLifecycleTransition) -> Bool {
        switch transition {
        case .session, .quarantineRecoveryStarted, .quarantineRecoveryFinished:
            true
        case .leaseAcquired, .leaseReleased, .leaseReleaseStale, .claimAcquired, .claimReleased:
            false
        }
    }

    /// What a viewer sees of the catalog: everything except the observation clock, which
    /// changes on every read.
    struct ObservableCatalog: Hashable, Sendable {
        struct Device: Hashable, Sendable {
            let deviceID: DeviceID
            let name: String
            let runtime: String
            let hardwareModel: String?
            let modelName: String?
            let manufacturer: String?
            let observedState: DeviceObservedState
            let bootIdentity: String?
            let sessionReadiness: SessionReadiness
            let diagnostic: SafeDiagnostic?
            /// A physical device's routes and the one in use: a cable pulled or a Wi-Fi route that
            /// came up changes only this, and the viewer must hear it.
            let physicalConnection: PhysicalDeviceConnection?
            /// A remembered physical device that was unplugged, or plugged back: the list must
            /// hear it though the rest of the entry may be the same.
            let presence: DevicePresence?
            let isKnown: Bool
            let lastSeenMilliseconds: Int64?
            let lastTransport: DeviceTransport?
            let lastHadWirelessRoute: Bool
        }

        let devices: [Device]
        let diagnostics: [SafeDiagnostic]
        let notConfigured: [HostPlatformSetup]
        let configurationRequired: Bool
    }

    static func observable(_ snapshot: DeviceDiscoverySnapshot) -> ObservableCatalog {
        ObservableCatalog(
            devices: snapshot.devices.map { device in
                .init(
                    deviceID: device.deviceID,
                    name: device.name,
                    runtime: device.runtime,
                    hardwareModel: device.hardwareModel,
                    modelName: device.modelName,
                    manufacturer: device.manufacturer,
                    observedState: device.observedState,
                    bootIdentity: device.bootIdentity,
                    sessionReadiness: device.sessionReadiness,
                    diagnostic: device.diagnostic,
                    physicalConnection: device.physicalConnection,
                    presence: device.presence,
                    isKnown: device.isKnown,
                    lastSeenMilliseconds: device.lastSeenMilliseconds,
                    lastTransport: device.lastTransport,
                    lastHadWirelessRoute: device.lastHadWirelessRoute
                )
            },
            diagnostics: snapshot.diagnostics,
            notConfigured: snapshot.notConfigured,
            configurationRequired: snapshot.configurationRequired
        )
    }
}

/// One discovery owed, however many signals asked for it: a request wakes the reader only when
/// none is pending; the reader takes the request just before it reads, so a signal that lands
/// during the read asks for the next one.
private final class DaemonDeviceCatalogPendingRead: Sendable {
    let wakeups: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private let pending = Mutex(false)

    init() {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        wakeups = stream
        self.continuation = continuation
    }

    func request() {
        let wake = pending.withLock { isPending in
            guard !isPending else { return false }
            isPending = true
            return true
        }
        if wake { continuation.yield() }
    }

    func take() {
        pending.withLock { $0 = false }
    }

    func finish() {
        continuation.finish()
    }
}
