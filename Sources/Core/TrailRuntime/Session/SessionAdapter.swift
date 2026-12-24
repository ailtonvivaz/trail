public protocol DeviceSessionConnection: Sendable {
    /// Functional round-trip. A live process or open port alone is not readiness.
    func ping() async throws

    /// Functional fence the Runtime runs before granting a lease: on publication, on reacquire
    /// and after an input-surface repair. An adapter whose Runner starts on demand proves its
    /// host substrate (plus a Runner that is already live) here, so a stream-only owner never
    /// pays for or starts a Runner. `ping()` stays the full functional round-trip.
    func confirmLeaseReadiness() async throws

    /// Idempotently tears down Trail-owned resources without shutting down the user's device.
    func shutdown() async -> SessionTeardownReport
}

public extension DeviceSessionConnection {
    func confirmLeaseReadiness() async throws {
        try await ping()
    }
}

/// A connection that puts back device state Trail changed on the user's behalf (a screen reader
/// it turned on) when the daemon stops. A Session that only retires for idleness keeps it: the
/// next acquisition finds the device as it was left.
public protocol RuntimeShutdownPreparingConnection: DeviceSessionConnection {
    /// Best effort and bounded by the connection itself; failures are logged, never thrown.
    func prepareForRuntimeShutdown() async
}

public extension SessionClientKind {
    /// Owners that read the perception tree and act on its elements, so a probe from them gets the
    /// full functional round-trip (on Android that is the Runner; the iOS ping proves the host
    /// and never starts a Runner). The Desktop and Trail Mobile only need the lease fence.
    var drivesRunner: Bool {
        switch self {
        case .cli, .mcp: true
case .desktop, .remote, .test, .unknown, .daemon: false
        }
    }
}

public protocol SessionAdapter: DeviceDiscoveryProvider {
    var namespace: DeviceNamespace { get }

    /// Bounded, read-only host probe. It may discover configured devices, but never boots one or
    /// creates a Session.
    func probeHostReadiness() async throws -> HostReadinessProbe

    /// Which toolchain this adapter resolved and how it was picked, for the probe and the doctor.
    func hostToolchainEvidence() async -> HostToolchainEvidence?

    /// Rediscovers one device for discovery or Session creation without booting it or starting a
    /// Runner. A ready generation is fenced by its authenticated connection rather than paying
    /// for out-of-band platform rediscovery on every lease.
    func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor

    /// Idempotently starts a stopped virtual device without acquiring a Session lease.
    func startDevice(_ deviceID: DeviceID) async throws -> DeviceStartResult

    /// Like `startDevice(_:)`, and with `coldBoot` the device powers on instead of restoring a saved
    /// boot snapshot. The default ignores `coldBoot`: only an adapter that restores snapshots has
    /// anything to skip.
    func startDevice(_ deviceID: DeviceID, coldBoot: Bool) async throws -> DeviceStartResult

    /// Idempotently stops a virtual device after the Runtime has fenced and retired its Session.
    func stopDevice(_ deviceID: DeviceID) async throws -> DeviceStopResult

    /// Deletes a virtual device from the host after the Runtime has fenced and retired its Session
    /// and stopped it. Irreversible. The default throws `capabilityUnavailable`.
    func deleteDevice(_ deviceID: DeviceID) async throws -> DeviceDeleteResult

    /// Restarts a virtual device after the Runtime has fenced and retired its Session. A stopped
    /// device is only started (`wasStopped`). The default stops and starts it again; an adapter
    /// with a native guest reboot overrides it.
    func restartDevice(_ deviceID: DeviceID) async throws -> DeviceRestartResult

    /// Transactionally creates a ready connection for exactly one generation.
    ///
    /// Implementations roll back every started effect on failure and throw `SessionSetupFailure`
    /// whenever cleanup certainty must cross the adapter boundary.
    func createSession(
        for device: DeviceDescriptor,
        token: GenerationToken,
        policy: RuntimePolicy
    ) async throws -> any DeviceSessionConnection

    /// The device's power state read locally, without a platform round-trip, for the Runtime's
    /// power watch: a device that stops outside Trail (Device Hub, `simctl`) must end its Session,
    /// or a Runner host left behind can boot it again. `nil` when the adapter has no such cheap
    /// read; the watch then leaves that device alone.
    ///
    /// A physical adapter answers from its in-memory presence, never a device round trip. For a
    /// device with a live generation it answers for the transport that generation rides on:
    /// transport gone is `.unavailable`, so the watch ends the Session; with no live generation,
    /// present over any transport is `.started`. Reopening belongs to the Runtime (the next lease
    /// creates the next generation); an adapter never reconnects by itself. Its presence monitor
    /// feeds `DaemonDeviceCatalogChanges`, so the watch reacts at once.
    func livePowerState(of deviceID: DeviceID) async -> DeviceObservedState?

    /// A better route of the same boot than the live Session's is usable now (the cable plugged in
    /// under a Wi-Fi Session). The Runtime moves the Session to it when no action runs. Answers
    /// from memory like `livePowerState`; the default is `false`.
    func livePreferredRouteAvailable(of deviceID: DeviceID) async -> Bool

    /// True while the adapter expects a brief, self-healing Session drop (e.g. macOS switching an
    /// iOS 26 device's USB configuration for CoreMediaIO capture). `DeviceUsageKeeper` keeps `.inUse`
    /// quietly while reopening instead of flashing "Reconnecting". Default is `false`.
    func expectsTransientReconnect(of deviceID: DeviceID) async -> Bool

    /// For a physical device whose `livePowerState` is `.unavailable`: why, as the adapter sees
    /// it now (disconnected, no longer trusted, OS unsupported). Nil reads as disconnected.
    func liveUnavailability(of deviceID: DeviceID) async -> SafeDiagnostic?

    /// The device was out of this daemon's hands since its last generation (another Trail held it,
    /// or it was disconnected) and the next generation is about to open. What the adapter remembers
    /// about the device from before (a Runner it installed) may no longer hold and is checked again.
    /// The default remembers nothing.
    func deviceReturned(_ deviceID: DeviceID) async

    /// Proves that no Runner/resource from an uncertain generation remains. A physical device
    /// out of reach (disconnected) cannot be proven clean: its report carries a `deviceNotReady`
    /// failure, so the quarantine keeps saying the device is disconnected.
    func recoverSessionAbsence(for deviceID: DeviceID) async -> SessionTeardownReport

    /// Runs after all slots have reached a terminal state.
    func shutdownAdapter() async -> [CleanupFailure]
}

public extension SessionAdapter {
    func livePowerState(of deviceID: DeviceID) async -> DeviceObservedState? {
        nil
    }

    func liveUnavailability(of _: DeviceID) async -> SafeDiagnostic? {
        nil
    }

    func livePreferredRouteAvailable(of _: DeviceID) async -> Bool {
        false
    }

    func expectsTransientReconnect(of _: DeviceID) async -> Bool {
        false
    }

    func deviceReturned(_: DeviceID) async {}

    func hostToolchainEvidence() async -> HostToolchainEvidence? { nil }

    func probeHostReadiness() async throws -> HostReadinessProbe {
        if case let .notConfigured(setup) = await hostPlatformConfiguration() {
            return try HostReadinessProbe.notConfigured(setup)
        }
        let devices = try await discoverDevices()
        return try HostReadinessProbe.discovery(
            adapterID: adapterID,
            namespace: namespace,
            devices: devices,
            toolchain: await hostToolchainEvidence()
        )
    }

    func startDevice(_ deviceID: DeviceID) async throws -> DeviceStartResult {
        let device = try await resolveDevice(deviceID)
        guard device.observedState == .started else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This Session adapter cannot start the selected device.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        return DeviceStartResult(device: device, alreadyStarted: true)
    }

    func startDevice(_ deviceID: DeviceID, coldBoot _: Bool) async throws -> DeviceStartResult {
        try await startDevice(deviceID)
    }

    func stopDevice(_ deviceID: DeviceID) async throws -> DeviceStopResult {
        let device = try await resolveDevice(deviceID)
        guard device.observedState == .stopped else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This Session adapter cannot stop the selected device.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        return DeviceStopResult(device: device, alreadyStopped: true)
    }

    func deleteDevice(_ deviceID: DeviceID) async throws -> DeviceDeleteResult {
        throw TrailError(
            code: .capabilityUnavailable,
            message: "This Session adapter cannot delete the selected device.",
            details: [.init(key: "deviceId", value: deviceID.rawValue)]
        )
    }

    func restartDevice(_ deviceID: DeviceID) async throws -> DeviceRestartResult {
        let stopped = try await stopDevice(deviceID)
        let started = try await startDevice(deviceID)
        return DeviceRestartResult(device: started.device, wasStopped: stopped.alreadyStopped)
    }
}
