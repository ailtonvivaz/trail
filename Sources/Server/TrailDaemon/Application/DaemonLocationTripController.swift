import TrailRuntime
import TrailTools

enum DaemonLocationTripControl: Sendable, Hashable {
    case pause
    case resume
    /// Another travel mode for the running trip: only the speed, from the next step.
    case configure(mode: LocationTravelMode)
    case stop
}

private struct DaemonLocationPositionSink: LocationTripPositionSink {
    let runtimeService: DaemonRuntimeService
    let access: DeviceSessionAccess

    func setLocation(_ coordinates: LocationCoordinates, place: LocationPlace?) async throws {
        try await runtimeService.setLocation(
            coordinates,
            place: place,
            provenance: .trip,
            using: access
        )
    }
}

/// Owns the Session lease for one active trip. The lease remains alive until the trip reaches a
/// terminal phase, any client stops or replaces it, or daemon/device teardown closes it.
///
/// Every status the player takes is published to `states` (the `locationTrip` observation
/// topic) and drives the terminal release: nothing here reads the player on a timer.
actor DaemonLocationTripController {
    private static let logger = TrailLogger(.daemon, "location-trip")

    let deviceID: DeviceID
    let ownerID: String

    private let runtimeService: DaemonRuntimeService
    private let session: DaemonRuntimeService.OpenedSession
    private let player: LocationTripPlayer
    private var monitorTask: Task<Void, Never>?
    private var closed = false

    private init(
        deviceID: DeviceID,
        ownerID: String,
        runtimeService: DaemonRuntimeService,
        session: DaemonRuntimeService.OpenedSession,
        player: LocationTripPlayer
    ) {
        self.runtimeService = runtimeService
        self.deviceID = deviceID
        self.ownerID = ownerID
        self.session = session
        self.player = player
    }

    static func open(
        runtimeService: DaemonRuntimeService,
        deviceID: DeviceID,
        owner: SessionOwnerRequest,
        path: LocationTripPath,
        pathRevision: UInt64?,
        states: DaemonDeviceStateBoard<LocationTripStatus>,
        clock: any LocationTripClock = ContinuousLocationTripClock()
    ) async throws -> DaemonLocationTripController {
        let session = try await runtimeService.openSession(deviceID: deviceID, owner: owner)
        // Latest phase only: the terminal phase is the last one a run takes, so it is never lost.
        let (phases, phase) = AsyncStream<LocationTripPhase>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        let player = LocationTripPlayer(
            sink: DaemonLocationPositionSink(
                runtimeService: runtimeService,
                access: session.handle.access
            ),
            clock: clock,
            onStatusChange: { status in
                states.publish(status, for: deviceID)
                phase.yield(status.phase)
            }
        )
        do {
            try await player.start(
                path: path,
                ownerID: owner.clientInstanceID,
                pathRevision: pathRevision
            )
        } catch {
            phase.finish()
            await session.handle.close()
            throw error
        }
        let controller = DaemonLocationTripController(
            deviceID: deviceID,
            ownerID: owner.clientInstanceID,
            runtimeService: runtimeService,
            session: session,
            player: player
        )
        await controller.startTerminalMonitor(phases: phases, finish: { phase.finish() })
        return controller
    }

    func status() async -> LocationTripStatus {
        await player.status()
    }

    /// Any client may control the trip (one trip per device, the last action wins); `ownerID` only
    /// says who started it.
    func control(_ control: DaemonLocationTripControl) async throws -> LocationTripStatus {
        switch control {
        case .pause:
            try await player.pause()
        case .resume:
            try await player.resume()
        case let .configure(mode):
            _ = try await player.configure(mode: mode)
        case .stop:
            try await player.stop()
            await finishAndAwaitMonitor()
        }
        return await player.status()
    }

    /// A new trip replaces this one: publishes `routing` (the road is being traced) without
    /// stopping the device where it is, so clients never see a `stopped` between the two trips.
    func beginRouting(destination: LocationPlace?, mode: LocationTravelMode, ownerID: String) async {
        await player.markRouting(destination: destination, mode: mode, ownerID: ownerID)
    }

    /// The new trip could not be planned: publishes `failed` (the terminal phase releases the lease).
    func fail(_ reason: LocationTripFailureReason, description: String?) async {
        await player.markFailed(reason, description: description)
    }

    /// Gives the Session back without publishing a status: the caller has published the next one
    /// (the replacing trip's first step).
    func release() async {
        await finishAndAwaitMonitor()
    }

    func close() async {
        guard !closed else { return }
        let current = await player.status()
        if current.phase == .routing || current.phase == .playing || current.phase == .paused {
            do {
                try await player.stop()
            } catch {
                Self.logger.debug(
                    "Failed to stop Location trip during teardown",
                    [
                        "device": .public(deviceID),
                        "error.type": .type(of: error),
                    ]
                )
            }
        }
        await finishAndAwaitMonitor()
    }

    /// Releases the Session as soon as the player reports a terminal phase. The player tells each
    /// phase it takes (`phases`, latest-only), so the release follows the event, not a timer.
    private func startTerminalMonitor(
        phases: AsyncStream<LocationTripPhase>,
        finish: @escaping @Sendable () -> Void
    ) {
        guard monitorTask == nil else {
            finish()
            return
        }
        let deviceID = deviceID
        monitorTask = Task { [weak self] in
            defer { finish() }
            for await phase in phases {
                switch phase {
                case .completed, .failed, .stopped:
                    await self?.releaseSessionAfterTerminal()
                    return
                case .paused:
                    await self?.persistPosition()
                case .idle, .routing, .playing:
                    continue
                }
            }
            if !Task.isCancelled {
                Self.logger.debug(
                    "Location trip phase stream ended before a terminal phase",
                    ["device.id": .id(deviceID.rawValue)]
                )
            }
        }
    }

    /// Trip steps stay in memory; the position it pauses or ends on goes to disk.
    private func persistPosition() {
        guard !closed else { return }
        runtimeService.persistAppliedLocation(using: session.handle.access)
    }

    private func releaseSessionAfterTerminal() async {
        guard !closed else { return }
        persistPosition()
        closed = true
        monitorTask = nil
        await session.handle.close()
    }

    private func finishAndAwaitMonitor() async {
        let monitor = monitorTask
        monitorTask = nil
        monitor?.cancel()
        await monitor?.value
        guard !closed else { return }
        persistPosition()
        closed = true
        await session.handle.close()
    }
}
