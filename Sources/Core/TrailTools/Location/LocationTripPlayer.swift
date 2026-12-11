import Foundation

public protocol LocationTripPositionSink: Sendable {
    /// `place` is non-nil only on the final step of a trip (the destination), so arrival titles the
    /// applied state; every other step passes `nil`.
    func setLocation(_ coordinates: LocationCoordinates, place: LocationPlace?) async throws
}

public protocol LocationTripClock: Sendable {
    func sleep(for duration: Duration) async throws
}

public struct ContinuousLocationTripClock: LocationTripClock {
    private let clock = ContinuousClock()

    public init() {}

    public func sleep(for duration: Duration) async throws {
        try await clock.sleep(for: duration)
    }
}

public enum LocationTripPhase: String, Codable, Hashable, Sendable {
    case idle
    /// The daemon is tracing the road (planner running); no position is stepping yet.
    case routing
    case playing
    case paused
    case stopped
    case completed
    case failed
}

public enum LocationTripFailureReason: String, Codable, Hashable, Sendable {
    case noRoute
    case placeNotFound
    case originUnknown
    case geoUnavailable
    case device
}

public struct LocationTripStatus: Codable, Hashable, Sendable {
    public let phase: LocationTripPhase
    public let ownerID: String?
    public let currentSegmentIndex: Int?
    public let currentCoordinates: LocationCoordinates?
    public let elapsedMilliseconds: UInt64
    public let distanceMeters: Double
    public let pathDistanceMeters: Double
    public let mode: LocationTravelMode?
    public let effectiveSpeedMetersPerSecond: Double?
    public let destination: LocationPlace?
    public let pathRevision: UInt64?
    public let remainingMeters: Double
    public let remainingSeconds: Double?
    public let failureReason: LocationTripFailureReason?
    public let failureDescription: String?

    public init(
        phase: LocationTripPhase,
        ownerID: String? = nil,
        currentSegmentIndex: Int? = nil,
        currentCoordinates: LocationCoordinates? = nil,
        elapsedMilliseconds: UInt64 = 0,
        distanceMeters: Double = 0,
        pathDistanceMeters: Double = 0,
        mode: LocationTravelMode? = nil,
        effectiveSpeedMetersPerSecond: Double? = nil,
        destination: LocationPlace? = nil,
        pathRevision: UInt64? = nil,
        remainingMeters: Double = 0,
        remainingSeconds: Double? = nil,
        failureReason: LocationTripFailureReason? = nil,
        failureDescription: String? = nil
    ) {
        self.phase = phase
        self.ownerID = ownerID
        self.currentSegmentIndex = currentSegmentIndex
        self.currentCoordinates = currentCoordinates
        self.elapsedMilliseconds = elapsedMilliseconds
        self.distanceMeters = distanceMeters
        self.pathDistanceMeters = pathDistanceMeters
        self.mode = mode
        self.effectiveSpeedMetersPerSecond = effectiveSpeedMetersPerSecond
        self.destination = destination
        self.pathRevision = pathRevision
        self.remainingMeters = remainingMeters
        self.remainingSeconds = remainingSeconds
        self.failureReason = failureReason
        self.failureDescription = failureDescription
    }

    public var fractionCompleted: Double {
        guard pathDistanceMeters > 0 else {
            return phase == .completed ? 1 : 0
        }
        return min(1, max(0, distanceMeters / pathDistanceMeters))
    }
}

public enum LocationTripPlayerError: Error, Hashable, Sendable, CustomStringConvertible {
    case invalidState(expected: String, actual: LocationTripPhase)

    public var description: String {
        switch self {
        case let .invalidState(expected, actual):
            "The location trip must be \(expected), but is \(actual.rawValue)."
        }
    }
}

/// One trip per device. Any client may pause, resume, stop, reconfigure or replace it (the owner id
/// is kept for attribution, not for permission): the last action wins.
public actor LocationTripPlayer {
    private let sink: any LocationTripPositionSink
    private let clock: any LocationTripClock
    /// Told every status this player takes, in order, as it takes it (routing, start, each step,
    /// pause, resume, configure, stop, the end): its owner publishes them instead of reading on a timer.
    private let onStatusChange: (@Sendable (LocationTripStatus) -> Void)?

    private var phase: LocationTripPhase = .idle
    private var path: LocationTripPath?
    private var mode: LocationTravelMode?
    private var destination: LocationPlace?
    private var pathRevision: UInt64?
    private var ownerID: String?
    private var runID: UUID?
    private var tripTask: Task<Void, Never>?
    private var currentSegmentIndex: Int?
    private var currentCoordinates: LocationCoordinates?
    private var elapsedMilliseconds: UInt64 = 0
    private var distanceMeters = 0.0
    private var failureReason: LocationTripFailureReason?
    private var failureDescription: String?

    public init(
        sink: any LocationTripPositionSink,
        clock: any LocationTripClock = ContinuousLocationTripClock(),
        onStatusChange: (@Sendable (LocationTripStatus) -> Void)? = nil
    ) {
        self.sink = sink
        self.clock = clock
        self.onStatusChange = onStatusChange
    }

    public func status() -> LocationTripStatus {
        makeStatus()
    }

    /// Publishes the `routing` phase while the daemon's planner traces the road. A running trip is
    /// superseded (its worker is cancelled); the device stays where the last step left it.
    public func markRouting(
        destination: LocationPlace?,
        mode: LocationTravelMode? = nil,
        ownerID: String? = nil
    ) async {
        await endRun()
        resetProgress()
        path = nil
        pathRevision = nil
        self.mode = mode
        self.destination = destination
        self.ownerID = ownerID.flatMap(Self.normalizedOwner)
        phase = .routing
        notifyStatusChange()
    }

    /// Publishes `failed` with a reason when the planner (or the origin) could not produce a path.
    public func markFailed(_ reason: LocationTripFailureReason, description: String? = nil) async {
        await endRun()
        phase = .failed
        ownerID = nil
        failureReason = reason
        failureDescription = description
        notifyStatusChange()
    }

    /// Starts `path` at its first point. A trip already running is superseded.
    public func start(
        path: LocationTripPath,
        ownerID: String,
        pathRevision: UInt64? = nil
    ) async throws {
        guard let normalizedOwner = Self.normalizedOwner(ownerID) else {
            throw LocationPlacesError.invalidValue(field: "ownerID", reason: "must not be empty")
        }
        await endRun()
        resetProgress()

        let newRunID = UUID()
        self.path = path
        mode = path.mode
        destination = path.destination
        self.pathRevision = pathRevision
        self.ownerID = normalizedOwner
        runID = newRunID
        phase = .playing
        currentSegmentIndex = 0
        currentCoordinates = path.points[0]
        notifyStatusChange()

        let arrivesAtOnce = path.distanceMeters == 0
        do {
            try Task.checkCancellation()
            try await sink.setLocation(path.points[0], place: arrivesAtOnce ? path.destination : nil)
            try Task.checkCancellation()
        } catch is CancellationError {
            cancelStart(runID: newRunID)
            throw CancellationError()
        } catch {
            fail(runID: newRunID, error: error)
            throw error
        }
        guard runID == newRunID else {
            throw CancellationError()
        }
        // A pause that landed while the first step was in flight is valid: resume launches the worker.
        if phase == .paused { return }
        guard phase == .playing else {
            throw CancellationError()
        }
        if arrivesAtOnce {
            complete(runID: newRunID)
            return
        }
        launchWorker(runID: newRunID)
    }

    public func pause() async throws {
        guard phase == .playing else {
            throw LocationTripPlayerError.invalidState(expected: "playing", actual: phase)
        }
        phase = .paused
        let task = tripTask
        tripTask = nil
        task?.cancel()
        notifyStatusChange()
        await task?.value
    }

    public func resume() throws {
        guard phase == .paused else {
            throw LocationTripPlayerError.invalidState(expected: "paused", actual: phase)
        }
        guard let runID else {
            throw LocationTripPlayerError.invalidState(expected: "an active trip", actual: phase)
        }
        phase = .playing
        launchWorker(runID: runID)
        notifyStatusChange()
    }

    /// Changes the travel mode of the running trip: only the speed, from the next step; the road is
    /// not re-traced.
    @discardableResult
    public func configure(mode: LocationTravelMode) throws -> LocationTripStatus {
        guard phase == .playing || phase == .paused else {
            throw LocationTripPlayerError.invalidState(expected: "playing or paused", actual: phase)
        }
        self.mode = mode
        notifyStatusChange()
        return makeStatus()
    }

    /// Ends the trip where it is (also while the road is still being traced).
    public func stop() async throws {
        guard phase == .playing || phase == .paused || phase == .routing else {
            throw LocationTripPlayerError.invalidState(expected: "routing, playing or paused", actual: phase)
        }
        phase = .stopped
        ownerID = nil
        runID = nil
        let task = tripTask
        tripTask = nil
        task?.cancel()
        notifyStatusChange()
        await task?.value
    }

    /// Cancels the worker of a running trip without publishing a status; the caller publishes the next one.
    private func endRun() async {
        runID = nil
        let task = tripTask
        tripTask = nil
        task?.cancel()
        await task?.value
    }

    private func resetProgress() {
        currentSegmentIndex = nil
        currentCoordinates = nil
        elapsedMilliseconds = 0
        distanceMeters = 0
        failureReason = nil
        failureDescription = nil
    }

    private static func normalizedOwner(_ value: String) -> String? {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.isEmpty ? nil : normalized
    }

    private func launchWorker(runID: UUID) {
        tripTask = Task { [weak self] in
            await self?.drive(runID: runID)
        }
    }

    private func drive(runID: UUID) async {
        do {
            while true {
                try Task.checkCancellation()
                guard self.runID == runID, phase == .playing, path != nil else { return }
                try await clock.sleep(for: .seconds(1))
                try Task.checkCancellation()
                // Read after the sleep: a mode change during the second applies to this step.
                guard self.runID == runID, phase == .playing, let path, let mode else { return }
                let candidateDistance = distanceMeters + mode.defaultSpeedMetersPerSecond
                let pathDistance = path.distanceMeters
                let reachesEnd = candidateDistance >= pathDistance
                let travelled = min(candidateDistance, pathDistance)
                let position = try LocationGeometry.position(
                    alongCoordinates: path.points,
                    distanceMeters: travelled
                )
                try await sink.setLocation(position.coordinates, place: reachesEnd ? path.destination : nil)
                try Task.checkCancellation()
                guard self.runID == runID, phase == .playing else { return }
                elapsedMilliseconds += 1_000
                distanceMeters = travelled
                currentSegmentIndex = position.segmentIndex
                currentCoordinates = position.coordinates
                if reachesEnd {
                    complete(runID: runID)
                    return
                }
                notifyStatusChange()
            }
        } catch is CancellationError {
            return
        } catch where Task.isCancelled {
            // A pause or stop cancelled this worker mid-step: the sink reports that as its own error
            // (the daemon's `cancelled`), not `CancellationError`. The trip is paused or stopped, not
            // failed.
            return
        } catch {
            fail(runID: runID, error: error)
        }
    }

    private func complete(runID: UUID) {
        guard self.runID == runID else { return }
        phase = .completed
        ownerID = nil
        self.runID = nil
        tripTask = nil
        notifyStatusChange()
    }

    private func cancelStart(runID: UUID) {
        guard self.runID == runID else { return }
        phase = .stopped
        ownerID = nil
        self.runID = nil
        tripTask = nil
        failureReason = nil
        failureDescription = nil
        notifyStatusChange()
    }

    private func fail(runID: UUID, error: any Error) {
        guard self.runID == runID else { return }
        phase = .failed
        ownerID = nil
        self.runID = nil
        tripTask = nil
        failureReason = .device
        failureDescription = String(reflecting: error)
        notifyStatusChange()
    }

    private func notifyStatusChange() {
        onStatusChange?(makeStatus())
    }

    private func makeStatus() -> LocationTripStatus {
        let pathDistance = path?.distanceMeters ?? 0
        let speed = mode?.defaultSpeedMetersPerSecond
        let remaining: Double
        switch phase {
        case .completed:
            remaining = 0
        case .playing, .paused, .stopped, .failed:
            remaining = path?.remaining(after: distanceMeters) ?? 0
        case .idle, .routing:
            remaining = 0
        }
        let remainingSeconds: Double? = switch phase {
        case .playing, .paused:
            speed.map { remaining / $0 }
        case .completed:
            0
        case .idle, .routing, .stopped, .failed:
            nil
        }
        return LocationTripStatus(
            phase: phase,
            ownerID: ownerID,
            currentSegmentIndex: currentSegmentIndex,
            currentCoordinates: currentCoordinates,
            elapsedMilliseconds: elapsedMilliseconds,
            distanceMeters: distanceMeters,
            pathDistanceMeters: pathDistance,
            mode: mode,
            effectiveSpeedMetersPerSecond: speed,
            destination: destination,
            pathRevision: pathRevision,
            remainingMeters: remaining,
            remainingSeconds: remainingSeconds,
            failureReason: failureReason,
            failureDescription: failureDescription
        )
    }
}
