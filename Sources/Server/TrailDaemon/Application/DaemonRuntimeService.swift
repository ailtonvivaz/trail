import Foundation
import Synchronization
import TrailRuntime
import TrailTools

/// The transport-neutral bridge from the daemon application to the sole Trail Runtime.
///
/// It deliberately exposes domain values rather than generated wire DTOs. HTTP and WebSocket
/// handlers map these values at the outer boundary.
struct DaemonRuntimeService: Sendable {
    struct OpenedSession: Sendable {
        let handle: SessionHandle
        let snapshot: SessionSnapshot
    }

    struct OpenedLogFollow: Sendable {
        let session: OpenedSession
        let request: LogFollowRequest
        let subscription: LogFollowProviderSubscription
    }

    let daemonBootID: String
    let adapterDescriptors: [DaemonAdapterDescriptor]

    private let runtime: RuntimeCoordinator
    private let clock: any RuntimeClock
    /// The host's catalog signals (CoreSimulator device set, adb device tracking), opened once for
    /// the daemon's life and shared by the power watch and the observations.
    private let hostCatalogSignal: ChangeSignal<Int>
    /// The relays of `observeSessionSignal`, each holding a Session lease while its signal lives.
    private let sessionSignals = DaemonSessionSignalRelays()
    private static let frameLogger = TrailLogger(.daemon, "device-frame")
    private static let useLogger = TrailLogger(.daemon, "device-use")
    private static let javascriptLogsLogger = TrailLogger(.daemon, "javascript-logs")
    /// One debugger session per app, shared by Logs and Network (a React Native that allows one debugger would otherwise drop Trail's own sessions.
    let inspectorSessions: ReactNativeInspectorSessions
    private let javascriptLogs: DaemonJavaScriptLogs
    /// One for the daemon: it remembers which physical device each React Native app instance was
    /// proven to run on, so each instance is challenged once.
    private let reactNativeLocator = ReactNativeInspectorLocator()

    /// A lease on the app's shared inspector session.
    var inspectorConnect: DaemonReactNativeInspector.Connect {
        { [inspectorSessions] target, endpoint in
            try await inspectorSessions.lease(target: target, endpoint: endpoint)
        }
    }
    private let sessionObservationSource: DaemonSessionObservationSource
    /// Every lease taken and let go, for who uses each device (`deviceDrivers`).
    let leaseChanges: DaemonLeaseChangeFeed
    private let deviceCatalog: DeviceCatalog
    private let knownDeviceTracker: KnownDeviceTracker
    private let knownDeviceChanges: ChangeSignal<Int>
    private let stoppingDevices = StoppingDevices()
    private let deviceObservationSource: DaemonDeviceObservationSource
    private let toolbox: TrailToolbox
    private let adapters: [any SessionAdapter]
    /// Granted by the user's Wi-Fi gestures below (use over Wi-Fi, pair, connect): the Bonjour browse and
    /// the adb server's mDNS wait for it.
    private let localNetwork: LocalNetworkIntent

    init(
        daemonBootID: String,
        adapters: [any SessionAdapter],
        toolProviders: [any ToolProvider] = [],
        adapterDescriptors: [DaemonAdapterDescriptor]? = nil,
        policy: RuntimePolicy = .default,
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        idGenerator: any RuntimeIDGenerator = UUIDRuntimeIDGenerator(),
        lifecycleSink: any RuntimeLifecycleEventSink = NoopRuntimeLifecycleEventSink(),
        ownership: any DeviceOwnershipRegistry = UnsharedDeviceOwnershipRegistry(),
        restoreLedger: any DeviceRestoreLedger = InMemoryDeviceRestoreLedger(),
        deviceCatalogChanges: DaemonDeviceCatalogChanges = .noHostSignals,
        knownDevices: any KnownDeviceStore = InMemoryKnownDeviceStore(),
        persistedLocationFile: URL? = nil,
        localNetwork: LocalNetworkIntent = LocalNetworkIntent()
    ) throws {
        self.localNetwork = localNetwork
        guard !daemonBootID.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "Daemon boot ID must not be empty."
            )
        }

        let descriptors = try adapterDescriptors ?? adapters.map {
            try DaemonAdapterDescriptor(
                adapterID: $0.adapterID,
                namespace: $0.namespace,
                status: .ready
            )
        }
        try Self.validate(descriptors: descriptors)

        self.daemonBootID = daemonBootID
        self.adapters = adapters
        let inspectorSessions = ReactNativeInspectorSessions()
        let inspectorConnect: DaemonReactNativeInspector.Connect = { target, endpoint in
            try await inspectorSessions.lease(target: target, endpoint: endpoint)
        }
        self.inspectorSessions = inspectorSessions
        javascriptLogs = DaemonJavaScriptLogs(connect: inspectorConnect)
        self.adapterDescriptors = descriptors.sorted {
            ($0.namespace.rawValue, $0.adapterID) < ($1.namespace.rawValue, $1.adapterID)
        }
        let locationStateStore = LocationAppliedStateStore(
            persistence: persistedLocationFile.map { LocationPersistedStateStore(fileURL: $0) }
        )
        let sessionObservationSink = DaemonSessionObservationSignalSink(
            downstream: LocationStateTrackingLifecycleSink(
                stateStore: locationStateStore,
                downstream: lifecycleSink
            )
        )
        let leaseChanges = DaemonLeaseChangeFeed()
        self.leaseChanges = leaseChanges
        let runtime = try RuntimeCoordinator(
            daemonBootID: daemonBootID,
            adapters: adapters,
            policy: policy,
            clock: clock,
            idGenerator: idGenerator,
            lifecycleSink: sessionObservationSink,
            leaseChangeSink: leaseChanges,
            ownership: ownership,
            restoreLedger: restoreLedger
        )
        self.runtime = runtime
        // A device stopped outside Trail ends its Session at once (`RuntimeCoordinator`): the watch
        // owns its own host signals (CoreSimulator device set, adb device tracking) for the
        // daemon's life, so it reacts whether or not a client observes the catalog; a long
        // interval is the safety net.
        let hostCatalogSignal = ChangeSignal<Int>()
        self.hostCatalogSignal = hostCatalogSignal
        let hostChanges = deviceCatalogChanges.open()
        Task {
            for await _ in hostChanges { hostCatalogSignal.notifyAll() }
        }
        runtime.startPowerWatch(changes: hostCatalogSignal.changes())
        // Another Trail on this Mac may ask for a device this one drives (the user's take over).
        runtime.startOwnershipWatch()
        // A reconnecting device tries at once when the host catalog or a holder changed, instead of
        // waiting for its next interval.
        let availability = ChangeSignals.merged([runtime.holderChanges(), hostCatalogSignal.changes()])
        Task { [weak runtime] in
            for await _ in availability {
                guard let runtime else { break }
                runtime.noteDeviceAvailability()
            }
        }
        self.clock = clock
        self.sessionObservationSource = DaemonSessionObservationSource(
            daemonBootID: daemonBootID,
            runtime: runtime,
            signalSink: sessionObservationSink
        )
        // The catalog lists what discovery sees plus the physical devices Trail remembers.
        let knownDeviceTracker = KnownDeviceTracker(
            discover: { await runtime.discoverDevices() },
            store: knownDevices,
            explainDisconnection: { deviceID in
                adapters.lazy
                    .compactMap { ($0 as? any PhysicalDeviceDisconnectionExplaining)?.disconnectionExplanation(for: deviceID) }
                    .first
            },
            deferredNetworkDevices: {
                var deferred: Set<DeviceID> = []
                for adapter in adapters {
                    guard let reporter = adapter as? any PhysicalDeviceDeferredPresenceReporting else { continue }
                    for deviceID in reporter.deferredNetworkDeviceIDs() where runtime.foreignHolder(of: deviceID) != nil {
                        deferred.insert(deviceID)
                    }
                }
                return deferred
            }
        )
        self.knownDeviceTracker = knownDeviceTracker
        // Forgetting a device changes the catalog with no host signal behind it.
        let knownDeviceChanges = ChangeSignal<Int>()
        self.knownDeviceChanges = knownDeviceChanges
        let catalog = DeviceCatalog(
            discover: { await knownDeviceTracker.snapshot() }
        )
        self.deviceCatalog = catalog
        self.deviceObservationSource = DaemonDeviceObservationSource(
            read: { await catalog.snapshot(forceRefresh: true) },
            catalogChanges: .merging([
                deviceCatalogChanges,
                DaemonDeviceCatalogChanges { knownDeviceChanges.changes() },
            ]),
            signalSink: sessionObservationSink
        )
        self.toolbox = try TrailToolbox(
            providers: toolProviders,
            locationStateStore: locationStateStore
        )
    }

    /// Static descriptors, with an adapter whose host toolchain is absent projected as
    /// `notConfigured` from the adapter's own evidence.
    func adapterHealth() async -> [DaemonAdapterDescriptor] {
        var result: [DaemonAdapterDescriptor] = []
        for descriptor in adapterDescriptors {
            guard let adapter = adapters.first(where: { $0.adapterID == descriptor.adapterID }),
                  case let .notConfigured(setup) = await adapter.hostPlatformConfiguration()
            else {
                result.append(descriptor)
                continue
            }
            result.append(descriptor.projecting(status: .notConfigured, diagnostic: setup.diagnostic))
        }
        return result
    }

    func discoverDevices() async -> DeviceDiscoverySnapshot {
        await deviceCatalog.snapshot(forceRefresh: true)
    }

    /// A host audio change only affects booted iOS simulators. Discovery of physical devices
    /// and Android emulators can wait on unrelated transports while Core Audio restarts.
    func openSimulators() async -> [DeviceDescriptor] {
        let simulators = adapters.filter { $0.namespace == .iOSSimulator }
        let snapshot = await DeviceDiscovery(providers: simulators).discover()
        return snapshot.devices.filter { $0.deviceID.namespace == .iOSSimulator && $0.observedState == .started }
    }

    /// The device as last discovered, without discovering again.
    func knownDevice(_ deviceID: DeviceID) async -> DeviceDescriptor? {
        await deviceCatalog.snapshot().devices.first { $0.deviceID == deviceID }
    }

    func openSessionObservation() async -> DaemonSessionObservationSubscription {
        await sessionObservationSource.open()
    }

    func openDeviceObservation() async -> DaemonDeviceObservationSubscription {
        await deviceObservationSource.open()
    }

    /// The other Trail holding each device of `snapshot`, for the ones another Trail holds.
    func deviceHolders(in snapshot: DeviceDiscoverySnapshot) -> [DeviceID: DeviceHolder] {
        var holders: [DeviceID: DeviceHolder] = [:]
        for device in snapshot.devices {
            if let holder = runtime.foreignHolder(of: device.deviceID) {
                holders[device.deviceID] = holder
            }
        }
        return holders
    }

    /// A signal each time another Trail may have taken or let go of a device.
    func holderChanges() -> AsyncStream<Void> {
        runtime.holderChanges()
    }

    /// The devices this daemon is stopping now (the catalog's `stopping` display state).
    func stoppingDeviceIDs() -> Set<DeviceID> {
        stoppingDevices.ids
    }

    /// A signal each time the set of devices being stopped changes.
    func stoppingChanges() -> AsyncStream<Void> {
        stoppingDevices.changes()
    }

    /// A signal each time a device may have become reachable to this daemon: another Trail took or
    /// let go of it, or the host reported a catalog change (a boot, a shutdown, an adb transport).
    func deviceAvailabilityChanges() -> AsyncStream<Void> {
        ChangeSignals.merged([runtime.holderChanges(), hostCatalogSignal.changes()])
    }

    /// `deviceAvailabilityChanges`, or a physical device someone began to use: the readings that
    /// open nothing by themselves may answer now.
    func deviceReadingRecoveries() -> AsyncStream<Void> {
        ChangeSignals.merged([deviceAvailabilityChanges(), runtime.sessionOpenings()])
    }

    /// The Session generations of a device for a passive companion: creates and keeps no Session.
    func sessionGenerations(deviceID: DeviceID) -> AsyncStream<SessionGenerationEvent> {
        runtime.sessionGenerations(deviceID: deviceID)
    }

    /// The other Trail on this Mac that holds `deviceID`, if any.
    func foreignHolder(of deviceID: DeviceID) -> DeviceHolder? {
        runtime.foreignHolder(of: deviceID)
    }

    /// The screen of a Session this daemon already has, watched without changing it
    /// (`RuntimeCoordinator.watchScreenStream`): waits for one, opens none.
    func watchScreenStream(deviceID: DeviceID) async throws -> ScreenStream {
        do {
            return try await runtime.watchScreenStream(deviceID: deviceID)
        } catch {
            throw Self.publicError(error, operation: "watch screen stream")
        }
    }

    /// The devices this daemon owns, now and after every change.
    func ownedDevices() -> AsyncStream<Set<DeviceID>> {
        runtime.ownedDevices()
    }

    /// Lets go of devices kept without a Session that the observation reports stopped.
    func releaseOwnershipOfStoppedDevices(in snapshot: DeviceDiscoverySnapshot) async {
        let report = await runtime.releaseOwnershipOfStoppedDevices(in: snapshot)
        for deviceID in report.released {
            Self.ownershipLogger.notice(
                "Let go of a device that stopped",
                ["device": .public(deviceID)]
            )
        }
        for unconfirmed in report.unconfirmed {
            Self.ownershipLogger.debug(
                "Kept a device reported stopped: its state could not be read",
                ["device": .public(unconfirmed.deviceID), "error": .error(unconfirmed.error)]
            )
        }
    }

    private static let ownershipLogger = TrailLogger(.daemon, "device-ownership")

    func hostReadiness(microphonePermission: String? = nil) async throws -> HostReadinessReport {
        let probes = try await withThrowingTaskGroup(
            of: HostReadinessProbe.self,
            returning: [HostReadinessProbe].self
        ) { group in
            for adapter in adapters {
                group.addTask {
                    do {
                        let probe = try await adapter.probeHostReadiness()
                        return try probe.checkingMicrophone(permission: microphonePermission)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch let error as TrailError where error.code == .cancelled {
                        throw error
                    } catch let error as TrailError {
                        return try HostReadinessProbe.unavailable(
                            adapterID: adapter.adapterID,
                            namespace: adapter.namespace,
                            diagnostic: SafeDiagnostic(
                                code: "host_readiness_probe_failed",
                                message: "A host readiness probe could not complete.",
                                fields: [
                                    .init(key: "adapterId", value: adapter.adapterID),
                                    .init(key: "cause", value: error.code.rawValue),
                                ]
                            )
                        )
                    } catch {
                        return try HostReadinessProbe.unavailable(
                            adapterID: adapter.adapterID,
                            namespace: adapter.namespace,
                            diagnostic: SafeDiagnostic(
                                code: "host_readiness_probe_failed",
                                message: "A host readiness probe could not complete.",
                                fields: [
                                    .init(key: "adapterId", value: adapter.adapterID),
                                    .init(key: "cause", value: "internal"),
                                ]
                            )
                        )
                    }
                }
            }

            var collected: [HostReadinessProbe] = []
            for try await probe in group {
                collected.append(probe)
            }
            return collected
        }
        return HostReadinessReport(
            probes: probes,
            pollExceptions: ObservationPollExceptions.all.map(\.report)
        )
    }

    func startDevice(deviceID: DeviceID, coldBoot: Bool = false) async throws -> DaemonDeviceStartResult {
        do {
            let result = try await runtime.startDevice(deviceID: deviceID, coldBoot: coldBoot)
            await deviceCatalog.invalidate()
            let snapshot = await deviceCatalog.snapshot(forceRefresh: true)
            guard let observed = snapshot.devices.first(where: { $0.deviceID == deviceID }),
                  let reference = try DeviceReferenceCatalog().references(
                      for: snapshot.devices
                  )[deviceID]
            else {
                throw TrailError(
                    code: .internal,
                    message: "Started device was omitted from refreshed discovery.",
                    details: [.init(key: "deviceId", value: deviceID.rawValue)]
                )
            }
            return DaemonDeviceStartResult(
                device: observed,
                reference: reference,
                alreadyStarted: result.alreadyStarted
            )
        } catch {
            throw Self.publicError(error, operation: "start device")
        }
    }

    func stopDevice(deviceID: DeviceID) async throws -> DaemonDeviceStopResult {
        stoppingDevices.begin(deviceID)
        defer { stoppingDevices.end(deviceID) }
        do {
            let result = try await runtime.stopDevice(deviceID: deviceID)
            await deviceCatalog.invalidate()
            let snapshot = await deviceCatalog.snapshot(forceRefresh: true)
            guard let observed = snapshot.devices.first(where: { $0.deviceID == deviceID }),
                  let reference = try DeviceReferenceCatalog().references(
                      for: snapshot.devices
                  )[deviceID]
            else {
                throw TrailError(
                    code: .internal,
                    message: "Stopped device was omitted from refreshed discovery.",
                    details: [.init(key: "deviceId", value: deviceID.rawValue)]
                )
            }
            return DaemonDeviceStopResult(
                device: observed,
                reference: reference,
                alreadyStopped: result.alreadyStopped
            )
        } catch {
            throw Self.publicError(error, operation: "stop device")
        }
    }

    /// Whether a restart of the device keeps its Session (and so its stream) alive.
    func restartKeepsSession(deviceID: DeviceID) async -> Bool {
        await runtime.restartKeepsSession(deviceID: deviceID)
    }

    func restartDevice(deviceID: DeviceID) async throws -> DaemonDeviceRestartResult {
        do {
            let result = try await runtime.restartDevice(deviceID: deviceID)
            await deviceCatalog.invalidate()
            let snapshot = await deviceCatalog.snapshot(forceRefresh: true)
            guard let observed = snapshot.devices.first(where: { $0.deviceID == deviceID }),
                  let reference = try DeviceReferenceCatalog().references(
                      for: snapshot.devices
                  )[deviceID]
            else {
                throw TrailError(
                    code: .internal,
                    message: "Restarted device was omitted from refreshed discovery.",
                    details: [.init(key: "deviceId", value: deviceID.rawValue)]
                )
            }
            return DaemonDeviceRestartResult(
                device: observed,
                reference: reference,
                wasStopped: result.wasStopped
            )
        } catch {
            throw Self.publicError(error, operation: "restart device")
        }
    }

    /// Current single-agent exclusive control holder for `deviceID`, or `nil` when free.
    func deviceControlHolder(for deviceID: DeviceID) async -> DeviceControlHolder? {
        await runtime.deviceControlHolder(for: deviceID)
    }

    /// Immediately clears any active agent's exclusive control reservation on `deviceID`.
    func releaseDeviceControl(for deviceID: DeviceID) async -> DeviceControlHolder? {
        await runtime.releaseDeviceControl(for: deviceID)
    }

    /// Emits devices whose exclusive agent control holder changed.
    func deviceControlChanges() async -> AsyncStream<Set<DeviceID>> {
        await runtime.deviceControlChanges()
    }

    /// Takes a device over from the other Trail on this Mac that drives it, at the user's request.
    /// Returns who had it, `nil` when nobody else did.
    func takeOverDevice(deviceID: DeviceID) async throws -> DeviceHolder? {
        do {
            let previous = try await runtime.takeOverDevice(deviceID: deviceID)
            // A physical device taken over is a device the user wants to use: ask for its use now
            // and answer without waiting for it to be ready (the device list shows it opening).
            // Nothing taken over (it was free) asks for nothing.
            if previous != nil, deviceID.namespace.environment == .physical {
                let runtime = runtime
                Task {
                    do {
                        _ = try await runtime.useDevice(deviceID: deviceID, deadline: .seconds(60))
                    } catch {
                        Self.useLogger.debug(
                            "Use after take over did not settle",
                            ["device.id": .private(deviceID.rawValue), "error.type": .type(of: error)]
                        )
                    }
                }
            }
            return previous
        } catch {
            throw Self.publicError(error, operation: "take over device")
        }
    }

    /// The device a selector names, ready to be operated on. A remembered physical device that is
    /// not connected resolves for listing and forgetting only (`resolveKnownDeviceSelector`):
    /// every other operation reports `device_not_ready` with `reason=disconnected`.
    func resolveDeviceSelector(
        _ selector: String,
        scope: DeviceSelectionScope = .started
    ) async throws -> DeviceID {
        let device = try await deviceCatalog.resolve(selector, scope: scope)
        guard device.presence != .disconnected else {
            throw Self.disconnectedError(device)
        }
        return device.deviceID
    }

    /// The device a selector names among everything listed, connected or not.
    func resolveKnownDeviceSelector(_ selector: String) async throws -> DeviceID {
        try await deviceCatalog.resolve(selector, scope: .discovered).deviceID
    }

    /// Removes a physical device from what Trail remembers. Refused for a virtual device (the
    /// platform keeps those), a connected one and while this daemon has a Session on the device.
    func forgetDevice(deviceID: DeviceID) async throws {
        let snapshot = await deviceCatalog.snapshot(forceRefresh: true)
        guard let device = snapshot.devices.first(where: { $0.deviceID == deviceID }) else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The device is not listed.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        guard device.environment == .physical else {
            throw TrailError(
                code: .invalidArgument,
                message: "Only a physical device can be forgotten; the platform keeps virtual devices.",
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "environment", value: device.environment.rawValue),
                ]
            )
        }
        let hasSession = await runtime.sessionSnapshots().contains { $0.deviceID == deviceID }
        let usageRequested = await runtime.deviceUsage()[deviceID]?.requested == true
        guard !hasSession, !usageRequested else {
            throw TrailError(
                code: .deviceInUseByThisTrail,
                message: "This Trail is using the device. Stop using it first (trail devices release), then forget it.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        guard device.presence != .connected else {
            throw TrailError(
                code: .invalidArgument,
                message: "Only a disconnected device can be forgotten.",
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "reason", value: "connected"),
                ]
            )
        }
        do {
            guard try await knownDeviceTracker.forget(deviceID) else {
                throw TrailError(
                    code: .deviceNotFound,
                    message: "Trail does not remember this device.",
                    details: [.init(key: "deviceId", value: deviceID.rawValue)]
                )
            }
        } catch let error as TrailError {
            throw error
        } catch {
            throw Self.publicError(error, operation: "forget device")
        }
        await deviceCatalog.invalidate()
        knownDeviceChanges.notifyAll()
    }

    /// Deletes a virtual device: "turn it off and delete it". Refused for a physical device (use
    /// `forgetDevice`), while another Trail holds the device and while an agent or CLI operation
    /// runs on it. A device that is on is stopped first (its Session retired like any stop).
    func deleteDevice(deviceID: DeviceID) async throws {
        try await requireDeletable(deviceID: deviceID)
        stoppingDevices.begin(deviceID)
        defer { stoppingDevices.end(deviceID) }
        do {
            _ = try await runtime.deleteDevice(deviceID: deviceID)
        } catch {
            throw Self.publicError(error, operation: "delete device")
        }
        // The device left the host: the catalog topic pushes the new list (no poll).
        await deviceCatalog.invalidate()
        _ = await deviceCatalog.snapshot(forceRefresh: true)
    }

    /// The refusals of `deleteDevice`, checked before anything is closed so a refused delete
    /// leaves the device's owners (mirror, holds, streams) untouched.
    func requireDeletable(deviceID: DeviceID) async throws {
        let snapshot = await deviceCatalog.snapshot(forceRefresh: true)
        guard let device = snapshot.devices.first(where: { $0.deviceID == deviceID }) else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The device is not listed.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        guard device.environment != .physical else {
            throw TrailError(
                code: .invalidArgument,
                message: "Only a virtual device can be deleted. To stop listing a physical device, forget it (trail devices forget).",
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "environment", value: device.environment.rawValue),
                ]
            )
        }
        if let holder = runtime.foreignHolder(of: deviceID) {
            throw holder.inUseError(
                deviceID: deviceID,
                message: "Another Trail on this Mac is using this device. Ask it to let go (take over the device), then delete it."
            )
        }
        let usage = await runtime.deviceUsage()[deviceID]
        guard (usage?.activeOperations ?? 0) == 0, usage?.requested != true else {
            throw TrailError(
                code: .deviceInUseByThisTrail,
                message: "An agent or command is still working on this device. Wait for it to finish, or stop using the device, then delete it.",
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
    }

    /// Asks the daemon to use a connected physical device and keep using it; returns once it is
    /// `inUse` or `failed`, or at `deadline` (`device_not_ready`, the request stays).
    func useDevice(deviceID: DeviceID, deadline: Duration = .seconds(60)) async throws -> DeviceUsage {
        do {
            return try await runtime.useDevice(deviceID: deviceID, deadline: deadline)
        } catch {
            throw Self.publicError(error, operation: "use device")
        }
    }

    /// Stops using a device; false when no request stood.
    func releaseDevice(deviceID: DeviceID) async -> Bool {
        await runtime.releaseDevice(deviceID: deviceID)
    }

    /// The use axis of every device with a Session slot or a request (memory only).
    func deviceUsage() async -> [DeviceID: DeviceUsage] {
        await runtime.deviceUsage()
    }

    /// A signal each time a use request or its state changed.
    func usageChanges() -> AsyncStream<Void> {
        runtime.usageChanges()
    }

    private static func disconnectedError(_ device: DeviceDescriptor) -> TrailError {
        TrailError(
            code: .deviceNotReady,
            message: "The device is not connected.",
            details: [
                .init(key: "deviceId", value: device.deviceID.rawValue),
                .init(key: "reason", value: "disconnected"),
            ]
        )
    }

    func sessionSnapshots() async -> [SessionSnapshot] {
        await runtime.sessionSnapshots()
    }

    func screenReaderStates() async -> [DeviceID: ScreenReaderState] {
        await runtime.screenReaderStates()
    }

    func probeSession(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> DaemonSessionProbeResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                // An owner that drives the Runner (CLI, MCP) gets the full functional round-trip;
                // the Desktop only needs the host substrate and never waits for a Runner.
                let receipt = owner.clientKind.drivesRunner
                    ? try await access.ping()
                    : try await access.confirmLeaseReadiness()
                try Task.checkCancellation()
                let deviceLock = try await access.deviceLockState()
                let snapshots = await runtime.sessionSnapshots()
                guard let snapshot = snapshots.first(where: {
                    $0.deviceID == access.deviceID
                        && $0.sessionID == access.sessionID
                        && $0.generation == access.generation
                }) else {
                    throw TrailError(
                        code: .internal,
                        message: "The Runtime omitted an owned Session from its snapshot.",
                        details: [
                            .init(key: "deviceId", value: access.deviceID.rawValue),
                            .init(key: "sessionId", value: access.sessionID),
                        ]
                    )
                }
                return DaemonSessionProbeResult(
                    session: snapshot,
                    ping: receipt,
                    released: true,
                    deviceLock: deviceLock
                )
            }
        } catch {
            throw Self.publicError(error, operation: "probe Session")
        }
    }

    func presentDevice(deviceID: DeviceID) async throws -> DevicePresentationReceipt {
        do {
            return try await runtime.presentDevice(deviceID: deviceID)
        } catch {
            throw Self.publicError(error, operation: "present device")
        }
    }

    func toolCapabilities(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> ToolCapabilityReport {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, kind: .read) { access in
                try await toolbox.capabilities(using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "list Tool capabilities")
        }
    }

    func readLogBackfill(
        deviceID: DeviceID,
        request: LogBackfillRequest,
        owner: SessionOwnerRequest
    ) async throws -> LogBackfillResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                // JavaScript-only reads skip the platform log: nothing from it would be kept.
                let system = request.source == .javascript
                    ? Self.emptyBackfill(request, access: access)
                    : try await toolbox.readLogBackfill(request, using: access)
                return try await javascriptLogs.backfill(request, system: system) { applicationID in
                    try await locateReactNative(applicationID: applicationID, using: access)
                }
            }
        } catch {
            throw Self.publicError(error, operation: "read log backfill")
        }
    }

    func exportLogArchive(
        deviceID: DeviceID,
        request: LogArchiveExportRequest,
        owner: SessionOwnerRequest
    ) async throws -> LogArchiveExportResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await toolbox.exportLogArchive(request, using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "export log archive")
        }
    }

    private static func emptyBackfill(_ request: LogBackfillRequest, access: DeviceSessionAccess) -> LogBackfillResult {
        LogBackfillResult(
            deviceID: access.deviceID,
            sessionID: access.sessionID,
            generation: access.generation,
            request: request,
            entries: [],
            truncated: false,
            droppedLineCount: 0,
            diagnostics: []
        )
    }

    func setLocation(
        deviceID: DeviceID,
        coordinates: LocationCoordinates,
        place: LocationPlace?,
        owner: SessionOwnerRequest
    ) async throws -> LocationMutationResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await toolbox.setLocation(coordinates, place: place, using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "set simulated location")
        }
    }

    func setLocation(
        _ coordinates: LocationCoordinates,
        place: LocationPlace? = nil,
        provenance: LocationAppliedProvenance = .direct,
        using access: DeviceSessionAccess
    ) async throws {
        do {
            _ = try await toolbox.setLocation(
                coordinates,
                place: place,
                provenance: provenance,
                using: access
            )
        } catch {
            throw Self.publicError(error, operation: "set simulated location")
        }
    }

    /// Persists the position a trip last applied (see `TrailToolbox.persistAppliedLocation`).
    func persistAppliedLocation(using access: DeviceSessionAccess) {
        toolbox.persistAppliedLocation(using: access)
    }

    func clearLocation(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> LocationMutationResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await toolbox.clearLocation(using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "clear simulated location")
        }
    }

    func currentLocation(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> LocationReadbackResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, kind: .read) { access in
                try await toolbox.currentLocation(using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "read current simulated location")
        }
    }

    func listAppPermissions(
        deviceID: DeviceID,
        bundleID: String,
        owner: SessionOwnerRequest
    ) async throws -> AppPermissionsResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, kind: .read) { access in
                try await toolbox.listPermissions(bundleID: bundleID, using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "list application permissions")
        }
    }

    func setAppPermission(
        deviceID: DeviceID,
        bundleID: String,
        kind: PermissionKind,
        status: PermissionStatus,
        owner: SessionOwnerRequest
    ) async throws -> PermissionMutationResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await toolbox.setPermission(
                    bundleID: bundleID,
                    kind: kind,
                    status: status,
                    using: access
                )
            }
        } catch {
            throw Self.publicError(error, operation: "set application permission")
        }
    }

    func resetAppPermissions(
        deviceID: DeviceID,
        bundleID: String,
        owner: SessionOwnerRequest
    ) async throws -> PermissionMutationResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await toolbox.resetPermissions(bundleID: bundleID, using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "reset application permissions")
        }
    }

    /// The platform's accessibility settings change signal for the device (no Session: it watches
    /// host files). Throws `capability_unavailable` when the platform has none.
    func biometricEnrollmentChanges(deviceID: DeviceID) async throws -> AsyncStream<Void> {
        try await toolbox.biometricEnrollmentChanges(for: deviceID)
    }

    func accessibilitySettingsChanges(deviceID: DeviceID) async throws -> AsyncStream<Void> {
        try await toolbox.accessibilitySettingsChanges(for: deviceID)
    }

    /// The safety interval of the device's permissions observation (no Session, no device I/O).
    func permissionsSafetyInterval(deviceID: DeviceID) -> Duration {
        toolbox.permissionsSafetyInterval(for: deviceID)
    }

    /// The provider's permission change signal for one application. The lease `owner` opens here
    /// lives as long as the stream: the Android signal borrows it. Dropping the stream or cancelling
    /// its consumer stops the provider's source and then releases the lease.
    func observePermissionChanges(
        deviceID: DeviceID,
        bundleID: String,
        owner: SessionOwnerRequest
    ) async throws -> AsyncStream<Void> {
        try await observeSessionSignal(deviceID: deviceID, owner: owner, operation: "observe application permissions") {
            try await toolbox.observePermissionChanges(bundleID: bundleID, using: $0)
        }
    }

    /// The provider's App Data change signal for one application (iOS Simulator: its data
    /// container, by FSEvents). The lease `owner` opens lives as long as the stream.
    func observeAppDataChanges(
        deviceID: DeviceID,
        applicationID: String,
        sourceID: String?,
        owner: SessionOwnerRequest
    ) async throws -> AsyncStream<Void> {
        try await observeSessionSignal(deviceID: deviceID, owner: owner, operation: "observe App Data") {
            try await toolbox.observeAppDataChanges(applicationID: applicationID, sourceID: sourceID, using: $0)
        }
    }

    /// The screen reader's speech change signal (`ScreenReaderSpeechChangeObserving`); the lease
    /// ends with the stream.
    func observeScreenReaderSpeechChanges(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> AsyncStream<Void> {
        try await observeSessionSignal(deviceID: deviceID, owner: owner, operation: "observe screen reader speech") {
            try await toolbox.observeScreenReaderSpeechChanges(using: $0)
        }
    }

    func detectBiometricPrompt(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> BiometricPromptResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, kind: .read) { access in
                try await toolbox.detectBiometricPrompt(using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "detect biometric prompt")
        }
    }

    func regionalSettings(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> RegionalSettingsResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, kind: .read) { access in
                try await toolbox.regionalSettings(using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "read language, region and time")
        }
    }

    func previewRegionalChanges(
        _ changes: RegionalChanges,
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> RegionalPreviewResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, kind: .read) { access in
                try await toolbox.previewRegionalChanges(changes, using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "preview language, region and time")
        }
    }

    func applyRegionalChanges(
        _ changes: RegionalChanges,
        relaunchArguments: [String],
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> RegionalMutationResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await toolbox.applyRegionalChanges(changes, relaunchArguments: relaunchArguments, using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "change language, region and time")
        }
    }

    func getBiometricEnrollment(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> BiometricEnrollmentResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, kind: .read) { access in
                try await toolbox.biometricEnrollment(using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "read biometric enrollment")
        }
    }

    func setBiometricEnrollment(
        deviceID: DeviceID,
        enrolled: Bool,
        owner: SessionOwnerRequest
    ) async throws -> BiometricEnrollmentResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await toolbox.setBiometricEnrollment(enrolled, using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "set biometric enrollment")
        }
    }

    func respondToBiometricPrompt(
        deviceID: DeviceID,
        outcome: BiometricMatchOutcome,
        owner: SessionOwnerRequest
    ) async throws -> BiometricMatchResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await toolbox.respondToBiometricPrompt(outcome, using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "respond to biometric prompt")
        }
    }

    func readClipboard(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> ClipboardReadResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, kind: .read) { access in
                try await toolbox.readClipboard(using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "read clipboard")
        }
    }

    func writeClipboard(
        deviceID: DeviceID,
        text: String,
        owner: SessionOwnerRequest
    ) async throws -> ClipboardWriteResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await toolbox.writeClipboard(text, using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "write clipboard")
        }
    }

    // MARK: Screen reader

    func screenReaderState(
        deviceID: DeviceID,
        enabled: Bool?,
        speechRate: Double? = nil,
        captionPanel: Bool? = nil,
        owner: SessionOwnerRequest
    ) async throws -> ScreenReaderStateResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, kind: .read) { access in
                if let captionPanel {
                    try await toolbox.setScreenReaderCaptionPanel(captionPanel, using: access)
                } else if let speechRate {
                    try await toolbox.setScreenReaderSpeechRate(speechRate, using: access)
                } else if let enabled {
                    try await toolbox.setScreenReaderEnabled(enabled, using: access)
                } else {
                    try await toolbox.screenReaderState(using: access)
                }
            }
        } catch {
            throw Self.publicError(error, operation: "screen reader state")
        }
    }

    func screenReaderCommand(
        deviceID: DeviceID,
        command: ScreenReaderCommand?,
        moveTo: ScreenReaderCursorTarget?,
        owner: SessionOwnerRequest
    ) async throws -> ScreenReaderCommandResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                if let command {
                    try await toolbox.performScreenReaderCommand(command, using: access)
                } else if let moveTo {
                    try await toolbox.moveScreenReaderCursor(to: moveTo, using: access)
                } else {
                    throw TrailError(
                        code: .invalidArgument,
                        message: "A screen reader command needs `command` or `moveTo`.",
                        details: [.init(key: "field", value: "command")]
                    )
                }
            }
        } catch {
            throw Self.publicError(error, operation: "screen reader command")
        }
    }

    enum ScreenReaderReadResult: Sendable {
        case cursor(ScreenReaderCursorResult)
        case speech(ScreenReaderSpeechResult)
        case announcements(ApplicationAnnouncementsResult)
    }

    func screenReaderRead(
        deviceID: DeviceID,
        read: String,
        since: ScreenReaderSpeechMark?,
        owner: SessionOwnerRequest
    ) async throws -> ScreenReaderReadResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, kind: .read) { access in
                switch read {
                case "cursor": .cursor(try await toolbox.screenReaderCursor(using: access))
                case "speech": .speech(try await toolbox.screenReaderSpeech(since: since, using: access))
                default: .announcements(try await toolbox.applicationAnnouncements(since: since, using: access))
                }
            }
        } catch {
            throw Self.publicError(error, operation: "screen reader read")
        }
    }

    func applicationScope(_ explicit: String?, deviceID: DeviceID, owner: SessionOwnerRequest) async -> String? {
        if let explicit { return explicit }
        return await runtime.selectedApplicationID(deviceID: deviceID, owner: owner)
    }

    func listApplications(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> ApplicationList {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, kind: .read) { access in
                try await access.listApplications()
            }
        } catch {
            throw Self.publicError(error, operation: "list applications")
        }
    }

    func applicationContext(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> DaemonApplicationContextResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, kind: .read) { access in
                let snapshot = try await access.applicationContextSnapshot()
                return DaemonApplicationContextResult(
                    deviceID: access.deviceID,
                    sessionID: access.sessionID,
                    sessionGeneration: access.generation,
                    snapshot: snapshot
                )
            }
        } catch {
            throw Self.publicError(error, operation: "read application context")
        }
    }

    func applicationIcon(
        deviceID: DeviceID,
        applicationID: String,
        owner: SessionOwnerRequest
    ) async throws -> DaemonApplicationIconResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, kind: .read) { access in
                DaemonApplicationIconResult(
                    deviceID: access.deviceID,
                    sessionID: access.sessionID,
                    generation: access.generation,
                    icon: try await access.applicationIcon(applicationID)
                )
            }
        } catch {
            throw Self.publicError(error, operation: "read application icon")
        }
    }

    func applicationDetails(
        deviceID: DeviceID,
        applicationID: String?,
        includeDataSize: Bool,
        owner: SessionOwnerRequest
    ) async throws -> ApplicationDetails {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, kind: .read) { access in
                try await access.applicationDetails(applicationID, includeDataSize: includeDataSize)
            }
        } catch {
            throw Self.publicError(error, operation: "read application details")
        }
    }

    func exportApplication(
        deviceID: DeviceID,
        applicationID: String?,
        destination: URL,
        owner: SessionOwnerRequest
    ) async throws -> ApplicationExport {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await access.exportApplication(applicationID, to: destination)
            }
        } catch {
            throw Self.publicError(error, operation: "export application")
        }
    }

    func performApplicationOperation(
        deviceID: DeviceID,
        operation: DaemonApplicationOperation,
        owner: SessionOwnerRequest
    ) async throws -> ApplicationOperationReceipt {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                switch operation {
                case let .select(applicationID):
                    try await access.selectApplication(applicationID)
                case let .install(bundleURL):
                    try await access.installApplication(at: bundleURL)
                case let .uninstall(applicationID):
                    try await access.uninstallApplication(applicationID)
                case let .launch(applicationID, options):
                    try await access.launchApplication(applicationID, options: options)
                case let .activate(applicationID):
                    try await access.activateApplication(applicationID)
                case let .terminate(applicationID):
                    try await access.terminateApplication(applicationID)
                case let .reset(applicationID):
                    try await access.resetApplication(applicationID)
                case let .clearData(applicationID):
                    try await access.clearApplicationData(applicationID)
                case let .openURL(url):
                    try await access.openURL(url)
                }
            }
        } catch {
            throw Self.publicError(error, operation: "perform application operation")
        }
    }

    func samplePerformance(
        deviceID: DeviceID,
        request: PerformanceSampleRequest,
        owner: SessionOwnerRequest
    ) async throws -> PerformanceSample {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await toolbox.samplePerformance(request, using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "sample performance")
        }
    }

    func openLogFollow(
        deviceID: DeviceID,
        request: LogFollowRequest,
        owner: SessionOwnerRequest
    ) async throws -> OpenedLogFollow {
        let opened = try await openSession(deviceID: deviceID, owner: owner)
        do {
            let subscription = try await followLogs(request, using: opened.handle.access)
            do {
                try Task.checkCancellation()
                return OpenedLogFollow(
                    session: opened,
                    request: request,
                    subscription: subscription
                )
            } catch {
                await subscription.close()
                throw error
            }
        } catch {
            await opened.handle.close()
            throw Self.publicError(error, operation: "open log follow")
        }
    }

    /// The platform follow, the app's JavaScript follow, or both in arrival order. JavaScript is
    /// best effort beside the platform log and required when it is the only source asked for.
    private func followLogs(
        _ request: LogFollowRequest,
        using access: DeviceSessionAccess
    ) async throws -> LogFollowProviderSubscription {
        let locate: DaemonJavaScriptLogs.Locate = { [self] applicationID in
            try await locateReactNative(applicationID: applicationID, using: access)
        }
        guard request.scope == .application, let applicationID = request.applicationID, request.source != .system else {
            return try await toolbox.followLogs(request, using: access)
        }
        if request.source == .javascript {
            return try await javascriptLogs.follow(applicationID: applicationID, locate: locate)
        }
        let system = try await toolbox.followLogs(request, using: access)
        do {
            let javascript = try await javascriptLogs.follow(applicationID: applicationID, locate: locate)
            return LogSourceMerge.follow(primary: system, secondary: [javascript])
        } catch {
            Self.javascriptLogsLogger.debug("JavaScript logs unavailable for follow", ["error": .error(error)])
            return system
        }
    }

    func captureAccessibilityTree(
        deviceID: DeviceID,
        options: AccessibilityTreeOptions,
        owner: SessionOwnerRequest
    ) async throws -> AccessibilityTreeResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, kind: .read) { access in
                try await toolbox.accessibilityTree(options: options, using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "capture accessibility tree")
        }
    }

    func accessibilityHitTest(
        deviceID: DeviceID,
        point: NormalizedPoint,
        owner: SessionOwnerRequest
    ) async throws -> AccessibilityHitTestResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, kind: .read) { access in
                try await toolbox.accessibilityHitTest(at: point, using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "perform accessibility hit-test")
        }
    }

    func readAccessibilitySettings(
        deviceID: DeviceID,
        mode: AccessibilitySettingsReadMode,
        owner: SessionOwnerRequest
    ) async throws -> AccessibilitySettingsResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, kind: .read) { access in
                try await toolbox.accessibilitySettings(mode: mode, using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "read accessibility settings")
        }
    }

    func applyAccessibilitySetting(
        deviceID: DeviceID,
        key: AccessibilitySettingKey,
        value: String,
        owner: SessionOwnerRequest
    ) async throws -> AccessibilitySettingMutationResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await toolbox.applyAccessibilitySetting(key: key, value: value, using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "apply accessibility setting")
        }
    }

    func restartAccessibilityService(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> AccessibilityServiceRestartResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await toolbox.restartAccessibilityService(using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "restart accessibility service")
        }
    }

    func restoreAccessibilitySettings(
        deviceID: DeviceID,
        settings: [AccessibilitySettingState],
        owner: SessionOwnerRequest
    ) async throws -> AccessibilitySettingsResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await toolbox.restoreAccessibilitySettings(settings, using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "restore accessibility settings")
        }
    }

    func listAppDataSources(
        deviceID: DeviceID,
        request: AppDataListSourcesRequest,
        owner: SessionOwnerRequest
    ) async throws -> AppDataSourceListResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, kind: .read) { access in
                try await toolbox.listAppDataSources(request, using: access)
            }
        } catch { throw Self.publicError(error, operation: "list App Data sources") }
    }

    func readAppDataContent(
        deviceID: DeviceID,
        request: AppDataReadContentRequest,
        owner: SessionOwnerRequest
    ) async throws -> AppDataContentResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, kind: .read) { access in
                try await toolbox.readAppDataContent(request, using: access)
            }
        } catch { throw Self.publicError(error, operation: "read App Data content") }
    }

    func readAppDataTable(
        deviceID: DeviceID,
        request: AppDataReadTableRequest,
        owner: SessionOwnerRequest
    ) async throws -> AppDataTableResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, kind: .read) { access in
                try await toolbox.readAppDataTable(request, using: access)
            }
        } catch { throw Self.publicError(error, operation: "read App Data table") }
    }

    func configureNetworkProxy(
        deviceID: DeviceID,
        request: NetworkProxyConfiguration,
        owner: SessionOwnerRequest
    ) async throws -> NetworkProxyConfigurationResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await toolbox.configureNetworkProxy(request, using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "configure Network proxy")
        }
    }

    func configureNetworkProxy(
        _ request: NetworkProxyConfiguration,
        using access: DeviceSessionAccess
    ) async throws -> NetworkProxyConfigurationResult {
        do {
            return try await toolbox.configureNetworkProxy(request, using: access)
        } catch {
            throw Self.publicError(error, operation: "configure Network proxy")
        }
    }

    /// Session-scoped React Native lookup for one request.
    func reactNativeStatus(
        deviceID: DeviceID,
        applicationID: String,
        owner: SessionOwnerRequest
    ) async throws -> ReactNativeStatus {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await locateReactNative(applicationID: applicationID, using: access).status
            }
        } catch {
            throw Self.publicError(error, operation: "read React Native status")
        }
    }

    /// The app's React Native inspector on this device (HTTP only; no debugger session). An app
    /// another debugger took is `displaced` and has no target to attach to until reconnected.
    func locateReactNative(
        applicationID: String,
        using access: DeviceSessionAccess
    ) async throws -> ReactNativeInspectorLocator.Located {
        let (device, others) = try await reactNativeDevice(access.deviceID)
        let located = try await toolbox.locateReactNative(
            applicationID: applicationID,
            device: device,
            otherDevices: others,
            using: access,
            locator: reactNativeLocator
        )
        guard located.status.state == .connected, let target = located.target,
              await inspectorSessions.displacement(of: target) != nil
        else { return located }
        return ReactNativeInspectorLocator.Located(
            status: ReactNativeStatus(state: .displaced, metro: located.status.metro, target: located.status.target),
            target: nil
        )
    }

    /// The device a React Native target must belong to, and the names of the other devices of its
    /// platform (a Simulator named "iPhone" reports the same name as a physical iPhone's app).
    private func reactNativeDevice(_ deviceID: DeviceID) async throws -> (DeviceDescriptor, [DeviceDescriptor]) {
        let devices = await deviceCatalog.snapshot().devices
        guard let device = devices.first(where: { $0.deviceID == deviceID }) else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The device is not in Trail's device list.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        return (device, devices.filter { $0.deviceID != deviceID && $0.platform == device.platform })
    }

    /// The user asks Trail to read the app again after another debugger took it.
    /// Takes nothing by itself: the next Tool that reads the app opens the session.
    func reconnectReactNative(
        deviceID: DeviceID,
        applicationID: String,
        owner: SessionOwnerRequest
    ) async throws -> ReactNativeStatus {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                let (device, others) = try await reactNativeDevice(access.deviceID)
                let located = try await toolbox.locateReactNative(
                    applicationID: applicationID,
                    device: device,
                    otherDevices: others,
                    using: access,
                    locator: reactNativeLocator
                )
                if let target = located.target { await inspectorSessions.clearDisplacement(of: target) }
                return located.status
            }
        } catch {
            throw Self.publicError(error, operation: "reconnect React Native")
        }
    }

    func clearNetworkProxy(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> NetworkProxyClearResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await toolbox.clearNetworkProxy(using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "clear Network proxy")
        }
    }

    func clearNetworkProxy(
        using access: DeviceSessionAccess
    ) async throws -> NetworkProxyClearResult {
        do {
            return try await toolbox.clearNetworkProxy(using: access)
        } catch {
            throw Self.publicError(error, operation: "clear Network proxy")
        }
    }

    func probeNetworkProxy(
        deviceID: DeviceID,
        request: NetworkProxyProbeRequest,
        owner: SessionOwnerRequest
    ) async throws -> NetworkProxyProbeResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await toolbox.probeNetworkProxy(request, using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "probe Network proxy")
        }
    }

    func probeNetworkProxy(
        _ request: NetworkProxyProbeRequest,
        using access: DeviceSessionAccess
    ) async throws -> NetworkProxyProbeResult {
        do {
            return try await toolbox.probeNetworkProxy(request, using: access)
        } catch {
            throw Self.publicError(error, operation: "probe Network proxy")
        }
    }

    func withMicrophoneSession(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        operation: @Sendable (DeviceSessionAccess) async throws -> MicrophoneState
    ) async throws -> MicrophoneState {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, operation: operation)
        } catch {
            throw Self.publicError(error, operation: "access the microphone")
        }
    }

    func describeCamera(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> CameraDescriptionResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await toolbox.describeCamera(using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "describe Camera")
        }
    }

    func listHostCameras(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> DaemonHostCameraCatalogResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                let catalog = try await toolbox.listHostCameras(using: access)
                return DaemonHostCameraCatalogResult(
                    deviceID: access.deviceID,
                    sessionID: access.sessionID,
                    generation: access.generation,
                    catalog: catalog
                )
            }
        } catch {
            throw Self.publicError(error, operation: "list host Cameras")
        }
    }

    func setCameraSource(
        _ selection: CameraSourceSelection,
        using access: DeviceSessionAccess
    ) async throws -> CameraMutationResult {
        do {
            return try await toolbox.setCameraSource(selection, using: access)
        } catch {
            throw Self.publicError(error, operation: "set Camera source")
        }
    }

    func clearCamera(using access: DeviceSessionAccess) async throws -> CameraMutationResult {
        do {
            return try await toolbox.clearCamera(using: access)
        } catch {
            throw Self.publicError(error, operation: "clear Camera")
        }
    }

    func clearCameraKeepingSelection(
        using access: DeviceSessionAccess
    ) async throws -> CameraMutationResult {
        do {
            return try await toolbox.clearCameraKeepingSelection(using: access)
        } catch {
            throw Self.publicError(error, operation: "clean up Camera")
        }
    }

    func cameraRuntimeHealth(
        using access: DeviceSessionAccess
    ) async throws -> CameraRuntimeHealthResult {
        do {
            return try await toolbox.cameraRuntimeHealth(using: access)
        } catch {
            throw Self.publicError(error, operation: "read Camera runtime health")
        }
    }

    /// The active Camera producer's health changes on the device (no device I/O per event).
    func observeCameraHealthChanges(
        using access: DeviceSessionAccess
    ) async throws -> AsyncStream<CameraRuntimeHealthResult> {
        do {
            return try await toolbox.observeCameraHealthChanges(using: access)
        } catch {
            throw Self.publicError(error, operation: "observe Camera producer health")
        }
    }

    func restartCameraRuntime(
        using access: DeviceSessionAccess
    ) async throws -> CameraMutationResult {
        do {
            return try await toolbox.restartCameraRuntime(using: access)
        } catch {
            throw Self.publicError(error, operation: "restart Camera runtime")
        }
    }

    func releaseCameraRuntime(
        using access: DeviceSessionAccess
    ) async throws -> CameraMutationResult {
        do {
            return try await toolbox.releaseCameraRuntime(using: access)
        } catch {
            throw Self.publicError(error, operation: "release Camera runtime")
        }
    }

    func confirmCameraActive(
        using access: DeviceSessionAccess
    ) async throws -> CameraActivationConfirmationResult {
        do {
            return try await toolbox.confirmCameraActive(using: access)
        } catch {
            throw Self.publicError(error, operation: "confirm Camera activation")
        }
    }

    func captureCameraPreview(
        deviceID: DeviceID,
        request: CameraPreviewRequest,
        owner: SessionOwnerRequest
    ) async throws -> CameraPreviewResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await toolbox.cameraPreview(request, using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "capture Camera preview")
        }
    }

    func readCameraCodes(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> CameraCodesResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await toolbox.readCameraCodes(using: access)
            }
        } catch {
            throw Self.publicError(error, operation: "read Camera codes")
        }
    }

    func getDeviceFold(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> DeviceFoldObservation {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, kind: .read) { access in
                try await access.foldState()
            }
        } catch {
            throw Self.publicError(error, operation: "read device fold")
        }
    }

    /// The device's own rotation lock ("rotate automatically"); `capability_unavailable` on a
    /// device without one.
    func getDeviceRotationLock(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> DeviceRotationLockObservation {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, kind: .read) { access in
                try await access.rotationLock()
            }
        } catch {
            throw Self.publicError(error, operation: "read device rotation lock")
        }
    }

    /// Turns the rotation automatic or locks it at its current turn, and reads the setting back in
    /// the same Session.
    func setDeviceRotationLock(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        automatic: Bool
    ) async throws -> DeviceRotationLockObservation {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await access.setRotationAutomatic(automatic)
                return try await access.rotationLock()
            }
        } catch {
            throw Self.publicError(error, operation: "set device rotation lock")
        }
    }

    /// The device's rotation lock change signal, like `observeFoldChanges`: the lease `owner`
    /// opens lives as long as the stream.
    func observeDeviceRotationLockChanges(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> AsyncStream<Void> {
        try await observeSessionSignal(deviceID: deviceID, owner: owner, operation: "observe device rotation lock") {
            try await $0.observeRotationLockChanges()
        }
    }

    /// The device's fold change signal. The lease `owner` opens here lives as long as the stream
    /// (the signal borrows it); dropping the stream or cancelling its consumer stops the
    /// connection's source and then releases the lease.
    /// The device's own location fix change signal (`DeviceLocationChangeObserving`); the lease
    /// ends with the stream.
    func observeDeviceLocationChanges(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> AsyncStream<Void> {
        try await observeSessionSignal(deviceID: deviceID, owner: owner, operation: "observe device location") {
            try await $0.observeDeviceLocationChanges()
        }
    }

    func observeFoldChanges(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> AsyncStream<Void> {
        try await observeSessionSignal(deviceID: deviceID, owner: owner, operation: "observe device fold") {
            try await $0.observeFoldChanges()
        }
    }

    /// The device's screen content change signal, like `observeFoldChanges`: the lease `owner`
    /// opens lives as long as the stream.
    func observeScreenContentChanges(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> AsyncStream<Void> {
        try await observeSessionSignal(deviceID: deviceID, owner: owner, operation: "observe screen changes") {
            try await $0.observeScreenContentChanges()
        }
    }

    /// The device's lock change signal, like `observeFoldChanges`: the lease `owner` opens lives
    /// as long as the stream.
    func observeDeviceLockChanges(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> AsyncStream<Void> {
        try await observeSessionSignal(deviceID: deviceID, owner: owner, operation: "observe device lock") {
            try await $0.observeDeviceLockChanges()
        }
    }

    /// The device's screen geometry change signal (a turn, a fold, a resize), like
    /// `observeFoldChanges`: the lease `owner` opens lives as long as the stream.
    func observeScreenGeometryChanges(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> AsyncStream<Void> {
        try await observeSessionSignal(deviceID: deviceID, owner: owner, operation: "observe screen geometry") {
            try await $0.observeScreenGeometryChanges()
        }
    }

    /// The device's application inventory change signal (installs, updates, removals).
    func observeApplicationInventoryChanges(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> AsyncStream<Void> {
        try await observeSessionSignal(deviceID: deviceID, owner: owner, operation: "observe application changes") {
            try await $0.observeApplicationInventoryChanges()
        }
    }

    /// The device's regional change signal (Settings, a shell), for the `regional` topic.
    func observeRegionalSettingsChanges(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> AsyncStream<Void> {
        try await observeSessionSignal(deviceID: deviceID, owner: owner, operation: "observe regional changes") {
            try await $0.observeRegionalSettingsChanges()
        }
    }

    /// The device's accessibility, display and screen reader settings change signal (Android
    /// Runner push), for the `accessibilitySettings` and `screenReader` topics.
    func observeSystemSettingsChanges(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> AsyncStream<Void> {
        try await observeSessionSignal(deviceID: deviceID, owner: owner, operation: "observe settings changes") {
            try await $0.observeSystemSettingsChanges()
        }
    }

    /// A Session change signal under a lease `owner` opens here, which lives as long as the
    /// stream; dropping it or cancelling its consumer stops the source and releases the lease.
    private func observeSessionSignal(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        operation: String,
        open: (DeviceSessionAccess) async throws -> AsyncStream<Void>
    ) async throws -> AsyncStream<Void> {
        let handle: SessionHandle
        do {
            handle = try await runtime.openSession(deviceID: deviceID, owner: owner)
        } catch {
            throw Self.publicError(error, operation: operation)
        }
        let changes: AsyncStream<Void>
        do {
            changes = try await open(handle.access)
        } catch {
            await handle.close()
            throw Self.publicError(error, operation: operation)
        }
        let (signals, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let sessionSignals = sessionSignals
        let relayID = sessionSignals.nextID()
        let relay = Task {
            for await _ in changes {
                continuation.yield()
            }
            continuation.finish()
            await handle.close()
            sessionSignals.remove(relayID)
        }
        sessionSignals.register(relayID, deviceID: deviceID, relay: relay)
        continuation.onTermination = { _ in relay.cancel() }
        return signals
    }

    /// Ends every Session signal of the device and waits for their leases to go. A stop or a
    /// restart that replaces the Session calls it with the other long owners: the signal ends
    /// only when the Runner channel closes, which waits for these very leases to drain.
    func closeSessionSignals(deviceID: DeviceID) async {
        await sessionSignals.close(deviceID: deviceID)
    }

    func getProtectedScreen(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> ProtectedScreenObservation {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, kind: .read) { access in
                try await access.protectedScreen()
            }
        } catch {
            throw Self.publicError(error, operation: "read protected screen")
        }
    }

    func changeDeviceFold(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        request: DeviceFoldChangeRequest
    ) async throws -> DeviceFoldReceipt {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await access.changeFold(request)
            }
        } catch {
            throw Self.publicError(error, operation: "change device fold")
        }
    }

    /// Holds the device in `orientation` (any device the platform can turn, foldable or not).
    func changeDeviceOrientation(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        orientation: DevicePhysicalOrientation
    ) async throws -> DeviceOrientationChange {
        let started = ContinuousClock.now
        do {
            let receipt = try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await access.setDeviceOrientation(orientation)
            }
            let elapsed = ContinuousClock.now - started
            return DeviceOrientationChange(
                deviceID: deviceID,
                receipt: receipt,
                orientation: orientation,
                durationNanoseconds: UInt64(max(elapsed.components.seconds, 0)) * 1_000_000_000
                    + UInt64(max(elapsed.components.attoseconds, 0) / 1_000_000_000)
            )
        } catch {
            throw Self.publicError(error, operation: "change device orientation")
        }
    }

    func getScreenInfo(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> ScreenInfo {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, kind: .read) { access in
                let screen = try await access.screenGeometry()
                try Task.checkCancellation()
                return screen
            }
        } catch {
            throw Self.publicError(error, operation: "read screen geometry")
        }
    }

    func captureScreenshot(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> ScreenCapture {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, kind: .read) { access in
                let capture = try await access.captureScreenshot()
                try Task.checkCancellation()
                return capture
            }
        } catch {
            throw Self.publicError(error, operation: "capture screenshot")
        }
    }

    /// Resolves the provider-neutral physical frame through one finite Runtime Session. The cache
    /// may reuse a descriptor within the same generation, but it never opens a second Runtime.
    func resolveDeviceFrame(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        cache: DaemonDeviceFrameStore
    ) async throws -> DaemonDeviceFrameResolution {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await cache.resolve(using: access)
            }
        } catch is CancellationError {
            throw Self.publicError(CancellationError(), operation: "resolve device frame")
        } catch {
            // A stopped, booting or not-yet-ready device still has its physical shell: clients
            // never show a bare screen while the live, rotated frame is unavailable.
            Self.frameLogger.debug(
                "Live device frame unavailable; trying the shell frame",
                [
                    "device": .public(deviceID),
                    "cause": .error(error),
                ]
            )
            do {
                if let shell = try await runtime.resolveShellFrame(deviceID: deviceID) {
                    return try await cache.publishShell(
                        shell,
                        deviceID: deviceID,
                        resolvedAtMonotonicNanoseconds: clock.now()
                    )
                }
            } catch {
                Self.frameLogger.debug(
                    "Shell frame fallback failed",
                    [
                        "device": .public(deviceID),
                        "cause.type": .type(of: error),
                    ]
                )
            }
            throw Self.publicError(error, operation: "resolve device frame")
        }
    }

/// Resolves the device's 3D model through one finite Session: the fold capability answers
    /// whether the device has a hinge; the store owns the host file and its digest.
    func resolveDeviceModel(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        store: DaemonDeviceModelStore
    ) async throws -> DaemonDeviceModelResolution {
        // The model follows the device's hardware (an Android fold's AVD device), as the clients
        // pick it (`FoldDeviceModel(hardwareModel:)`).
        let hardwareModel = await runtime.discoverDevices().devices
            .first { $0.deviceID == deviceID }?.hardwareModel
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await store.resolve(using: access, hardwareModel: hardwareModel)
            }
        } catch {
            throw Self.publicError(error, operation: "resolve device model")
        }
    }

    /// Hardware profiles whose shell art Trail downloaded (the `deviceArt` topic).
    func downloadedShellArt() async -> [String] {
        await runtime.downloadedShellArt()
    }

    /// Yields after each shell art download lands.
    func shellArtChanges() -> AsyncStream<Void> {
        runtime.shellArtChanges()
    }

    /// Why the device has, or lacks, its shell. Host metadata only: no Session.
    func diagnoseDeviceFrame(deviceID: DeviceID) async throws -> DeviceShellFrameDiagnosis {
        do {
            return try await runtime.diagnoseShellFrame(deviceID: deviceID)
        } catch {
            throw Self.publicError(error, operation: "diagnose device frame")
        }
    }

    /// Rewrites the device's host configuration so it has its shell (only when `confirmed`),
    /// then drops the cached frame so the next request resolves the repaired shell.
    func repairDeviceFrame(
        deviceID: DeviceID,
        confirmed: Bool,
        cache: DaemonDeviceFrameStore
    ) async throws -> DeviceShellFrameRepairResult {
        do {
            let result = try await runtime.repairShellFrame(deviceID: deviceID, confirmed: confirmed)
            if result.applied {
                await cache.invalidate(deviceID: deviceID)
                Self.frameLogger.notice(
                    "Device shell frame repaired",
                    ["device": .public(deviceID)]
                )
            }
            return result
        } catch {
            throw Self.publicError(error, operation: "repair device frame")
        }
    }

    func capturePerceptionSnapshot(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        request: PerceptionRequest?
    ) async throws -> PerceptionSnapshot {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, kind: .read) { access in
                let snapshot = try await access.capturePerceptionSnapshot(request)
                try Task.checkCancellation()
                return snapshot
            }
        } catch {
            throw Self.publicError(error, operation: "capture perception snapshot")
        }
    }

    func scroll(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        request: ScrollRequest
    ) async throws -> ScrollResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await access.scroll(request)
            }
        } catch {
            throw Self.publicError(error, operation: "scroll")
        }
    }

    func performInput(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        request: InputActionRequest
    ) async throws -> ActionReceipt {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner) { access in
                try await access.performInput(request)
            }
        } catch {
            throw Self.publicError(error, operation: "perform input action")
        }
    }

    func waitForSynchronization(
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        request: SynchronizationWaitRequest
    ) async throws -> SynchronizationResult {
        do {
            return try await runtime.withSession(deviceID: deviceID, owner: owner, kind: .read) { access in
                try await access.waitForSynchronization(request)
            }
        } catch {
            throw Self.publicError(error, operation: "wait for synchronization")
        }
    }

    func openSession(
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async throws -> OpenedSession {
        let handle: SessionHandle
        do {
            handle = try await runtime.openSession(deviceID: deviceID, owner: owner)
        } catch {
            throw Self.publicError(error, operation: "open Session hold")
        }

        do {
            try Task.checkCancellation()
            let snapshots = await runtime.sessionSnapshots()
            guard let snapshot = snapshots.first(where: {
                $0.deviceID == handle.access.deviceID
                    && $0.sessionID == handle.access.sessionID
                    && $0.generation == handle.access.generation
            }) else {
                throw TrailError(
                    code: .internal,
                    message: "The Runtime omitted an owned Session from its snapshot.",
                    details: [
                        .init(key: "deviceId", value: handle.access.deviceID.rawValue),
                        .init(key: "sessionId", value: handle.access.sessionID),
                    ]
                )
            }
            try Task.checkCancellation()
            return OpenedSession(handle: handle, snapshot: snapshot)
        } catch {
            await handle.close()
            throw Self.publicError(error, operation: "open Session hold")
        }
    }

    func shutdown() async -> RuntimeShutdownReport {
        await runtime.shutdown()
    }

    private static func validate(descriptors: [DaemonAdapterDescriptor]) throws {
        var adapterIDs: Set<String> = []
        for descriptor in descriptors {
            guard adapterIDs.insert(descriptor.adapterID).inserted else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Daemon adapter descriptors must have unique IDs.",
                    details: [.init(key: "adapterId", value: descriptor.adapterID)]
                )
            }
        }
    }

    // MARK: Physical device pairing and Wi‑Fi connection

    private func pairingAdapter(for platform: DevicePlatform) throws -> any PhysicalDevicePairingAdapter {
        let candidates = adapters.compactMap { $0 as? any PhysicalDevicePairingAdapter }
        guard let adapter = candidates.first(where: { $0.namespace.platform == platform }) else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Physical devices of this platform cannot be paired or connected over the network.",
                details: [.init(key: "platform", value: platform.rawValue)]
            )
        }
        return adapter
    }

    /// The adapter that switches a platform's physical devices to Wi‑Fi from their cable: Android
    /// through its pairing adapter, an iPhone through its lockdown switches.
    private func wirelessAdapter(for namespace: DeviceNamespace) throws -> any PhysicalDeviceWirelessUsing {
        let candidates = adapters.compactMap { $0 as? any PhysicalDeviceWirelessUsing }
        guard let adapter = candidates.first(where: { $0.namespace == namespace }) else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This device cannot be switched to Wi‑Fi.",
                details: [.init(key: "platform", value: namespace.platform.rawValue)]
            )
        }
        return adapter
    }

    func startPhysicalDevicePairing(
        _ request: PhysicalDevicePairingRequest
    ) async throws -> PhysicalDevicePairingTicket {
        localNetwork.grant()
        do {
            return try await pairingAdapter(for: request.platform).startPairing(request)
        } catch {
            throw Self.publicError(error, operation: "start the pairing")
        }
    }

    /// One attempt, with its QR payload while it waits for the scan.
    func physicalDevicePairingTicket(id: String) async throws -> PhysicalDevicePairingTicket {
        for adapter in adapters.compactMap({ $0 as? any PhysicalDevicePairingAdapter }) {
            if let ticket = await adapter.pairingTicket(id: id) { return ticket }
        }
        throw Self.unknownPairing()
    }

    func cancelPhysicalDevicePairing(id: String) async throws -> PhysicalDevicePairing {
        for adapter in adapters.compactMap({ $0 as? any PhysicalDevicePairingAdapter }) {
            guard await adapter.pairingTicket(id: id) != nil else { continue }
            do {
                return try await adapter.cancelPairing(id: id)
            } catch {
                throw Self.publicError(error, operation: "cancel the pairing")
            }
        }
        throw Self.unknownPairing()
    }

    /// Every attempt that is running or ended recently, across platforms, without secrets.
    func physicalDevicePairings() async -> [PhysicalDevicePairing] {
        var all: [PhysicalDevicePairing] = []
        for adapter in adapters.compactMap({ $0 as? any PhysicalDevicePairingAdapter }) {
            all += await adapter.pairings()
        }
        return all.sorted { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) }
    }

    /// A signal at once and each time an attempt may have changed.
    func physicalDevicePairingChanges() -> AsyncStream<Void> {
        ChangeSignals.merged(adapters.compactMap { ($0 as? any PhysicalDevicePairingAdapter)?.pairingChanges() })
    }

    func isADBLocalNetworkBlocked() async -> Bool {
        for provider in adapters.compactMap({ $0 as? any ADBLocalNetworkEvidenceProviding }) {
            if await provider.isADBLocalNetworkBlocked() { return true }
        }
        return false
    }

    func isADBServerRestartOffered() async -> Bool {
        for provider in adapters.compactMap({ $0 as? any ADBLocalNetworkEvidenceProviding }) {
            if await provider.isADBServerRestartOffered() { return true }
        }
        return false
    }

    func adbLocalNetworkEvidenceChanges() -> AsyncStream<Void> {
        ChangeSignals.merged(adapters.compactMap {
            ($0 as? any ADBLocalNetworkEvidenceProviding)?.adbLocalNetworkEvidenceChanges()
        })
    }

    func connectPhysicalDevice(platform: DevicePlatform, address: String) async throws -> DeviceID? {
        localNetwork.grant()
        do {
            return try await pairingAdapter(for: platform).connect(address: address)
        } catch {
            throw Self.publicError(error, operation: "connect the device")
        }
    }

    func disconnectPhysicalDevice(platform: DevicePlatform, address: String) async throws {
        do {
            try await pairingAdapter(for: platform).disconnect(address: address)
        } catch {
            throw Self.publicError(error, operation: "disconnect the device")
        }
    }

    func disconnectDeviceWireless(deviceID: DeviceID) async throws {
        do {
            try await pairingAdapter(for: deviceID.namespace.platform).disconnectWireless(for: deviceID)
        } catch {
            throw Self.publicError(error, operation: "disconnect the device's Wi‑Fi")
        }
    }

    func useDeviceOverWifi(deviceID: DeviceID) async throws {
        localNetwork.grant()
        do {
            try await wirelessAdapter(for: deviceID.namespace).useWirelessConnection(for: deviceID)
        } catch {
            throw Self.publicError(error, operation: "use the device over Wi‑Fi")
        }
    }

    /// Restarts the adb server through the first adapter that owns one. No such adapter (no
    /// Android SDK, so no adb) is `capability_unavailable`.
    ///
    /// Disturbs every program that shares the server, so the daemon itself refuses without the
    /// person's confirmation (`Trail-Confirm: true`, `SessionCallConfirmation`), whatever the client
    /// checked before: nothing is restarted, `confirmation_required` names the effect.
    func restartADBServer() async throws {
        guard SessionCallConfirmation.isConfirmed else {
            throw TrailError.confirmationRequired(ConfirmationRequest(
                effect: .adbServerRestart,
                scope: .everyCall,
                summary: Self.adbServerRestartSummary
            ))
        }
        guard let provider = adapters.compactMap({ $0 as? any ADBLocalNetworkEvidenceProviding }).first else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Trail has no adb to restart: install the Android SDK platform-tools.",
                details: [.init(key: "capability", value: "adbServer")]
            )
        }
        do {
            try await provider.restartADBServer()
        } catch {
            throw Self.publicError(error, operation: "restart the adb server")
        }
    }

    private static let adbServerRestartSummary =
        "Restarting the adb server disconnects other programs that use adb for about a second; they reconnect by themselves."

    private static func unknownPairing() -> TrailError {
        TrailError(
            code: .invalidArgument,
            message: "There is no such pairing attempt; it may have ended a while ago.",
            details: [.init(key: "field", value: "id")]
        )
    }

    private static func publicError(_ error: any Error, operation: String) -> TrailError {
        if let error = error as? TrailError {
            return error
        }
        if error is CancellationError {
            return TrailError(
                code: .cancelled,
                message: "The daemon operation was cancelled.",
                details: [.init(key: "operation", value: operation)]
            )
        }
        return TrailError(
            code: .internal,
            message: "The daemon could not \(operation).",
            causes: [.internal]
        )
    }
}

/// A turn the platform took: the Session mutation that carried it and how long it took.
struct DeviceOrientationChange: Sendable, Hashable {
    let deviceID: DeviceID
    let receipt: SessionMutationReceipt
    let orientation: DevicePhysicalOrientation
    let durationNanoseconds: UInt64
}

/// The live relays of the daemon's Session signals, by device, so a device transition can end them.
final class DaemonSessionSignalRelays: Sendable {
    private struct Relay {
        let deviceID: DeviceID
        let task: Task<Void, Never>
    }

    private struct State {
        var nextID: UInt64 = 0
        var relays: [UInt64: Relay] = [:]
    }

    private let state = Mutex(State())

    func nextID() -> UInt64 {
        state.withLock { state in
            state.nextID &+= 1
            return state.nextID
        }
    }

    func register(_ id: UInt64, deviceID: DeviceID, relay: Task<Void, Never>) {
        state.withLock { $0.relays[id] = Relay(deviceID: deviceID, task: relay) }
    }

    func remove(_ id: UInt64) {
        _ = state.withLock { $0.relays.removeValue(forKey: id) }
    }

    /// Cancels the device's relays and waits for each to release its lease.
    func close(deviceID: DeviceID) async {
        let tasks = state.withLock { state in
            state.relays.values.filter { $0.deviceID == deviceID }.map(\.task)
        }
        for task in tasks { task.cancel() }
        for task in tasks { await task.value }
    }
}


/// The devices this daemon is stopping right now, so the catalog can say `stopping` instead of
/// `starting` while the platform reports the device as transitioning.
///
/// A count per device: overlapping stops of the same device keep it `stopping` until the last one
/// ends, instead of the first `end` clearing the state under the others.
final class StoppingDevices: Sendable {
    private let state = Mutex<[DeviceID: Int]>([:])
    private let signal = ChangeSignal<Int>()

    var ids: Set<DeviceID> { state.withLock { Set($0.keys) } }

    func changes() -> AsyncStream<Void> { signal.changes() }

    func begin(_ deviceID: DeviceID) {
        state.withLock { $0[deviceID, default: 0] += 1 }
        signal.notifyAll()
    }

    func end(_ deviceID: DeviceID) {
        state.withLock { counts in
            guard let count = counts[deviceID] else { return }
            counts[deviceID] = count > 1 ? count - 1 : nil
        }
        signal.notifyAll()
    }
}
