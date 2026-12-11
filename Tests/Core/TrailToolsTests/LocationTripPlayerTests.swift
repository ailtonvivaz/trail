import Foundation
import Synchronization
import Testing
import TrailRuntime
@testable import TrailTools

@Suite("Location trip player")
struct LocationTripPlayerTests {
    @Test("Follows the path, reports distance, titles the arrival and releases its owner")
    func completesTheTrip() async throws {
        let sink = LocationSinkSpy()
        let clock = ManualLocationTripClock()
        let player = LocationTripPlayer(sink: sink, clock: clock)
        let path = try makeShortPath()

        try await player.start(path: path, ownerID: "desktop")
        try await waitUntil { await clock.pendingCount == 1 }
        #expect(await sink.coordinates.count == 1)
        let requestedDelay = try #require(await clock.nextDuration)
        #expect(requestedDelay > .zero)

        await clock.advanceNext()
        try await waitUntil { await player.status().phase == .completed }

        let status = await player.status()
        #expect(status.ownerID == nil)
        #expect(status.currentSegmentIndex == 0)
        #expect(status.currentCoordinates == path.points.last)
        #expect(status.mode == .car)
        #expect(status.effectiveSpeedMetersPerSecond == LocationTravelMode.car.defaultSpeedMetersPerSecond)
        #expect(status.elapsedMilliseconds == 1_000)
        #expect(abs(status.distanceMeters - status.pathDistanceMeters) < 0.01)
        #expect(status.remainingMeters == 0)
        #expect(status.destination == path.destination)
        #expect(await sink.coordinates == path.points)
        // Only the arrival carries the destination.
        #expect(await sink.places == [nil, path.destination])
    }

    @Test("Pause cancels the pending step and resume continues the trip")
    func pausesAndResumes() async throws {
        let sink = LocationSinkSpy()
        let clock = ManualLocationTripClock()
        let player = LocationTripPlayer(sink: sink, clock: clock)
        try await player.start(path: makeLongPath(), ownerID: "desktop")
        try await waitUntil { await clock.pendingCount == 1 }

        try await player.pause()
        #expect(await player.status().phase == .paused)
        #expect(await clock.pendingCount == 0)
        #expect(await sink.coordinates.count == 1)

        try await player.resume()
        try await waitUntil { await clock.pendingCount == 1 }
        await clock.advanceNext()
        try await waitUntil { await sink.coordinates.count == 2 }
        #expect(await player.status().phase == .playing)
        try await player.stop()
    }

    @Test("A pause that cancels a step in flight pauses the trip even when the sink reports its own error")
    func pauseDuringStepWithSinkError() async throws {
        // The daemon's sink answers a cancelled write with `cancelled`, not `CancellationError`.
        let sink = SinkFailingOnCancel()
        let clock = ManualLocationTripClock()
        let player = LocationTripPlayer(sink: sink, clock: clock)
        try await player.start(path: makeLongPath(), ownerID: "desktop")
        try await waitUntil { await clock.pendingCount == 1 }
        await clock.advanceNext()
        try await waitUntil { await sink.waiting }

        try await player.pause()
        let paused = await player.status()
        #expect(paused.phase == .paused)
        #expect(paused.failureReason == nil)

        try await player.resume()
        #expect(await player.status().phase == .playing)
        try await player.stop()
    }

    @Test("A pause that lands while the first step is in flight is not a cancellation; resume continues")
    func pauseDuringFirstStep() async throws {
        let sink = GatedFirstStepSink()
        let clock = ManualLocationTripClock()
        let player = LocationTripPlayer(sink: sink, clock: clock)
        let path = try makeLongPath()

        let starting = Task { try await player.start(path: path, ownerID: "desktop") }
        try await waitUntil { await sink.firstStepStarted }
        try await player.pause()
        await sink.releaseFirstStep()
        try await starting.value

        #expect(await player.status().phase == .paused)
        #expect(await clock.pendingCount == 0)

        try await player.resume()
        try await waitUntil { await clock.pendingCount == 1 }
        #expect(await player.status().phase == .playing)
        try await player.stop()
    }

    @Test("Any client may stop the trip; no later coordinates arrive")
    func stopsFromAnyClient() async throws {
        let sink = LocationSinkSpy()
        let clock = ManualLocationTripClock()
        let player = LocationTripPlayer(sink: sink, clock: clock)
        try await player.start(path: makeLongPath(), ownerID: "owner-a")
        try await waitUntil { await clock.pendingCount == 1 }

        try await player.stop()
        await clock.advanceAll()
        await Task.yield()

        let status = await player.status()
        #expect(status.phase == .stopped)
        #expect(status.ownerID == nil)
        #expect(await sink.coordinates.count == 1)
    }

    @Test("Configure changes only the speed, from the next step, and needs a running trip")
    func configuresTheMode() async throws {
        let sink = LocationSinkSpy()
        let clock = ManualLocationTripClock()
        let player = LocationTripPlayer(sink: sink, clock: clock)
        await #expect(throws: LocationTripPlayerError.self) {
            try await player.configure(mode: .bike)
        }
        try await player.start(path: makeLongPath(mode: .walk), ownerID: "desktop")
        try await waitUntil { await clock.pendingCount == 1 }
        try await player.pause()

        let configured = try await player.configure(mode: .car)
        #expect(configured.mode == .car)
        #expect(configured.effectiveSpeedMetersPerSecond == LocationTravelMode.car.defaultSpeedMetersPerSecond)

        try await player.resume()
        try await waitUntil { await clock.pendingCount == 1 }
        await clock.advanceNext()
        try await waitUntil { await sink.coordinates.count == 2 }
        #expect(await player.status().distanceMeters == LocationTravelMode.car.defaultSpeedMetersPerSecond)
        try await player.stop()
    }

    @Test("Tells every status it takes, in order, as it takes it")
    func reportsEveryStatus() async throws {
        let recorder = LocationStatusRecorder()
        let sink = LocationSinkSpy()
        let clock = ManualLocationTripClock()
        let player = LocationTripPlayer(sink: sink, clock: clock) { recorder.append($0) }
        try await player.start(path: makeLongPath(), ownerID: "desktop")
        try await waitUntil { await clock.pendingCount == 1 }
        await clock.advanceNext()
        try await waitUntil { recorder.statuses.count == 2 }

        try await player.pause()
        try await player.resume()
        try await player.configure(mode: .bike)
        try await player.stop()

        let statuses = recorder.statuses
        #expect(statuses.map(\.phase) == [.playing, .playing, .paused, .playing, .playing, .stopped])
        #expect(statuses[0].elapsedMilliseconds == 0)
        #expect(statuses[1].elapsedMilliseconds == 1_000)
        #expect(statuses[4].mode == .bike)
        let current = await player.status()
        #expect(statuses.last == current)
    }

    @Test("A trip that completes on its own reports the completion last")
    func reportsCompletion() async throws {
        let recorder = LocationStatusRecorder()
        let clock = ManualLocationTripClock()
        let player = LocationTripPlayer(sink: LocationSinkSpy(), clock: clock) { recorder.append($0) }
        try await player.start(path: makeShortPath(), ownerID: "desktop")
        try await waitUntil { await clock.pendingCount == 1 }
        await clock.advanceNext()
        try await waitUntil { recorder.statuses.last?.phase == .completed }

        #expect(recorder.statuses.map(\.phase) == [.playing, .completed])
        #expect(recorder.statuses.last?.ownerID == nil)
    }

    @Test("Routing and failure are published without a path")
    func publishesRoutingAndFailure() async throws {
        let recorder = LocationStatusRecorder()
        let player = LocationTripPlayer(sink: LocationSinkSpy(), clock: ManualLocationTripClock()) { recorder.append($0) }
        let destination = try LocationPlace(name: "Park", coordinates: LocationCoordinates(latitude: 1, longitude: 1))

        await player.markRouting(destination: destination, mode: .walk, ownerID: "desktop")
        await player.markFailed(.noRoute, description: "No road.")

        let statuses = recorder.statuses
        #expect(statuses.map(\.phase) == [.routing, .failed])
        #expect(statuses[0].destination == destination)
        #expect(statuses[1].failureReason == .noRoute)
        #expect(statuses[1].ownerID == nil)
    }
}

/// Every status the player reported, in order.
private final class LocationStatusRecorder: Sendable {
    private let state = Mutex<[LocationTripStatus]>([])
    var statuses: [LocationTripStatus] { state.withLock { $0 } }
    func append(_ status: LocationTripStatus) { state.withLock { $0.append(status) } }
}

private actor LocationSinkSpy: LocationTripPositionSink {
    private(set) var coordinates: [LocationCoordinates] = []
    private(set) var places: [LocationPlace?] = []

    func setLocation(_ coordinates: LocationCoordinates, place: LocationPlace?) async throws {
        try Task.checkCancellation()
        self.coordinates.append(coordinates)
        places.append(place)
    }
}

/// Holds the first step until released, so a test can act while it is in flight.
private actor GatedFirstStepSink: LocationTripPositionSink {
    private(set) var firstStepStarted = false
    private var gate: CheckedContinuation<Void, Never>?
    private var released = false

    func setLocation(_ coordinates: LocationCoordinates, place: LocationPlace?) async throws {
        guard !firstStepStarted else { return }
        firstStepStarted = true
        if !released {
            await withCheckedContinuation { gate = $0 }
        }
    }

    func releaseFirstStep() {
        released = true
        gate?.resume()
        gate = nil
    }
}

/// Holds every step after the first until its task is cancelled, then fails with an error of its own.
private actor SinkFailingOnCancel: LocationTripPositionSink {
    private var calls = 0
    private(set) var waiting = false

    func setLocation(_: LocationCoordinates, place _: LocationPlace?) async throws {
        calls += 1
        guard calls > 1 else { return }
        waiting = true
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .milliseconds(2))
            } catch {
                break // Cancelled: the step ends below with the sink's own error.
            }
        }
        waiting = false
        throw TrailError(code: .cancelled, message: "The daemon operation was cancelled.")
    }
}

private actor ManualLocationTripClock: LocationTripClock {
    private struct Sleeper {
        let duration: Duration
        let continuation: CheckedContinuation<Void, any Error>
    }

    private var sleepers: [UUID: Sleeper] = [:]
    private var order: [UUID] = []
    private var cancelledBeforeInstall: Set<UUID> = []

    var pendingCount: Int { sleepers.count }
    var nextDuration: Duration? { order.first.flatMap { sleepers[$0]?.duration } }

    func sleep(for duration: Duration) async throws {
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if cancelledBeforeInstall.remove(id) != nil {
                    continuation.resume(throwing: CancellationError())
                } else {
                    sleepers[id] = Sleeper(duration: duration, continuation: continuation)
                    order.append(id)
                }
            }
        } onCancel: {
            Task { await self.cancel(id: id) }
        }
    }

    func advanceNext() {
        guard let id = order.first else { return }
        order.removeFirst()
        sleepers.removeValue(forKey: id)?.continuation.resume()
    }

    func advanceAll() {
        let pending = order
        order.removeAll()
        for id in pending {
            sleepers.removeValue(forKey: id)?.continuation.resume()
        }
    }

    private func cancel(id: UUID) {
        guard let sleeper = sleepers.removeValue(forKey: id) else {
            cancelledBeforeInstall.insert(id)
            return
        }
        order.removeAll { $0 == id }
        sleeper.continuation.resume(throwing: CancellationError())
    }
}

/// About 15.6 m: a car (16.7 m/s) arrives in one step.
private func makeShortPath() throws -> LocationTripPath {
    try LocationTripPath(
        points: [
            LocationCoordinates(latitude: 0, longitude: 0),
            LocationCoordinates(latitude: 0, longitude: 0.00014),
        ],
        mode: .car,
        destination: LocationPlace(name: "Office", coordinates: LocationCoordinates(latitude: 0, longitude: 0.00014))
    )
}

/// About 111 m: a car needs seven steps, a walk far more.
private func makeLongPath(mode: LocationTravelMode = .car) throws -> LocationTripPath {
    try LocationTripPath(
        points: [
            LocationCoordinates(latitude: 0, longitude: 0),
            LocationCoordinates(latitude: 0, longitude: 0.001),
        ],
        mode: mode
    )
}

private func waitUntil(
    attempts: Int = 1_000,
    _ condition: @escaping @Sendable () async -> Bool
) async throws {
    for _ in 0 ..< attempts {
        if await condition() { return }
        await Task.yield()
    }
    throw LocationPlacesError.storageFailure(operation: "test wait", description: "condition did not become true")
}
