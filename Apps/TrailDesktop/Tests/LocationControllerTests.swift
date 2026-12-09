import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Desktop Location controller")
struct LocationControllerTests {
    @Test(
        "Coordinate pairs parse accepted separators",
        arguments: [
            ("-23.55052, -46.633308", -23.55052, -46.633308),
            ("40.7128 -74.006", 40.7128, -74.006),
            ("51.5074; -0.1278", 51.5074, -0.1278),
        ]
    )
    func parsesCoordinatePairs(
        input: String,
        latitude: Double,
        longitude: Double
    ) throws {
        let coordinate = try DesktopLocationCoordinate.parsePair(input).get()
        #expect(coordinate.latitude == latitude)
        #expect(coordinate.longitude == longitude)
    }

    @Test("Coordinates reject non-finite and out-of-range values")
    func rejectsInvalidCoordinates() {
        #expect(throws: DesktopLocationValidationError.invalidLatitude) {
            try DesktopLocationCoordinate(latitude: .nan, longitude: 0)
        }
        #expect(throws: DesktopLocationValidationError.invalidLatitude) {
            try DesktopLocationCoordinate(latitude: 90.0001, longitude: 0)
        }
        #expect(throws: DesktopLocationValidationError.invalidLongitude) {
            try DesktopLocationCoordinate(latitude: 0, longitude: -.infinity)
        }
        #expect(throws: DesktopLocationValidationError.invalidLongitude) {
            try DesktopLocationCoordinate(latitude: 0, longitude: -180.0001)
        }
    }

    @MainActor
    @Test("The location topic sets the applied location and its place")
    func locationTopicSetsApplied() async throws {
        let service = LocationServiceSpy()
        let controller = LocationController(deviceID: "ios:one", isPhysical: false, service: service)
        let place = try makePlace("Ibirapuera")

        await controller.activate()
        #expect(controller.presentationState == .loading)
        await service.publishLocation(.applied(try makeReadback(
            .set(coordinates: place.coordinates, provenance: .direct, revision: 1),
            place: place
        )))

        #expect(await eventually { controller.presentationState == .ready })
        #expect(controller.applied == .set(coordinates: place.coordinates, place: place, provenance: .direct))
        #expect(controller.isSimulating)
        await service.publishLocation(.unknown)
        #expect(await eventually { controller.applied == .unknown })
        await controller.stop()
    }

    @MainActor
    @Test("The trip topic feeds trip, receipt time, mode and road points by revision")
    func tripTopicFeedsTripAndRoad() async throws {
        let service = LocationServiceSpy()
        let controller = LocationController(deviceID: "ios:one", isPhysical: false, service: service)
        let destination = try makePlace("Paulista")
        let point = try LocationCoordinates(latitude: -23.56, longitude: -46.65)

        await controller.activate()
        await service.publishTrip(makeTrip(.playing, mode: .bike, destination: destination, pathRevision: 3))
        #expect(await eventually { controller.trip?.phase == .playing })
        #expect(controller.tripReceivedAt != nil)
        #expect(controller.mode == .bike)
        #expect(controller.isTripActive)
        #expect(controller.roadPoints.isEmpty)

        await service.publishTripPath(makePath(revision: 2, points: [point]))
        #expect(await eventually { controller.tripPath?.pathRevision == 2 })
        #expect(controller.roadPoints.isEmpty)

        await service.publishTripPath(makePath(revision: 3, points: [point], destination: destination))
        #expect(await eventually { controller.roadPoints == [point] })
        #expect(controller.destination == destination)

        await service.publishTrip(makeTrip(.failed, failure: .noRoute))
        #expect(await eventually { controller.phase == .failed })
        #expect(controller.tripFailure != nil)
        #expect(!controller.isTripActive)
        await controller.stop()
    }

    @MainActor
    @Test("The places topic lists the recents pinned first, then newest use")
    func placesTopicSortsRecents() async throws {
        let service = LocationServiceSpy()
        let controller = LocationController(deviceID: "ios:one", isPhysical: false, service: service)
        let old = try makeSaved("Old", pinned: false, usedAt: 100)
        let recent = try makeSaved("Recent", pinned: false, usedAt: 300)
        let pinned = try makeSaved("Pinned", pinned: true, usedAt: 50)

        await controller.activate()
        await service.publishPlaces(LocationPlacesSnapshot(places: [old, recent, pinned], metadata: metadata))

        #expect(await eventually { controller.recents.count == 3 })
        #expect(controller.recents.map(\.name) == ["Pinned", "Recent", "Old"])
        await controller.stop()
    }

    @MainActor
    @Test("Start trip sends the destination and mode; the result comes by the topics")
    func startTripSendsMode() async throws {
        let service = LocationServiceSpy()
        let controller = LocationController(deviceID: "ios:one", isPhysical: false, service: service)
        let place = try makePlace("Mercado")

        controller.startTrip(to: place, mode: .walk)

        #expect(await eventually { await service.calls().starts.count == 1 })
        let start = try #require(await service.calls().starts.first)
        #expect(start.destination == .place(place))
        #expect(start.mode == .walk)
        #expect(controller.mode == .walk)
        #expect(await eventually { controller.pendingActions == 0 })
        #expect(controller.trip == nil)
    }

    @MainActor
    @Test("The mode picker reconfigures a running trip and only sets the mode otherwise")
    func setModeFollowsTrip() async throws {
        let service = LocationServiceSpy()
        let controller = LocationController(deviceID: "ios:one", isPhysical: false, service: service)

        controller.setMode(.run)
        #expect(controller.mode == .run)
        #expect(await service.calls().controls.isEmpty)

        await controller.activate()
        await service.publishTrip(makeTrip(.playing, mode: .run))
        #expect(await eventually { controller.isTripActive })
        controller.setMode(.car)

        #expect(await eventually { await service.calls().controls.count == 1 })
        let control = try #require(await service.calls().controls.first)
        #expect(control.action == .configure)
        #expect(control.mode == .car)

        controller.pause()
        controller.endTrip()
        #expect(await eventually { await service.calls().controls.count == 3 })
        #expect(await service.calls().controls.map(\.action) == [.configure, .pause, .stop])
        await controller.stop()
    }

    @MainActor
    @Test("Teleport, stop simulating and recents actions reach the service")
    func placeActionsReachService() async throws {
        let service = LocationServiceSpy()
        let controller = LocationController(deviceID: "ios:one", isPhysical: true, service: service)
        let place = try makePlace("Casa")
        let saved = try makeSaved("Casa", pinned: false, usedAt: 10)

        controller.teleport(place)
        controller.stopSimulating()
        controller.pin(saved)
        controller.remove(saved)

        #expect(await eventually { await service.calls().teleports.count == 1 })
        #expect(await eventually { await service.calls().clears == 1 })
        #expect(await eventually { await service.calls().pins.count == 1 })
        #expect(await eventually { await service.calls().deletes == [saved.id] })
        #expect(await service.calls().pins.first?.pinned == true)
    }

    @MainActor
    @Test("A malformed coordinate pair sets an error and selects nothing")
    func invalidPairSetsError() throws {
        let controller = LocationController(deviceID: "ios:one", isPhysical: false, service: LocationServiceSpy())

        #expect(controller.selectCoordinates(pairText: "91, 0") == false)
        #expect(controller.presentedError?.technicalCode == "location_invalid_latitude")
        #expect(controller.selected == nil)

        #expect(controller.selectCoordinates(pairText: "41.1579, -8.6291"))
        #expect(controller.presentedError == nil)
        #expect(controller.selected?.coordinates == (try LocationCoordinates(latitude: 41.1579, longitude: -8.6291)))
    }

    @MainActor
    @Test("Stop forgets the trip, the road, the recents and the selection")
    func stopForgetsEverything() async throws {
        let service = LocationServiceSpy()
        let controller = LocationController(deviceID: "ios:one", isPhysical: false, service: service)

        await controller.activate()
        await service.publishTrip(makeTrip(.paused))
        await service.publishPlaces(LocationPlacesSnapshot(
            places: [try makeSaved("A", pinned: false, usedAt: 1)],
            metadata: metadata
        ))
        #expect(await eventually { controller.trip != nil && controller.recents.count == 1 })
        controller.select(try makePlace("Picked"))

        await controller.stop()

        #expect(controller.presentationState == .inactive)
        #expect(controller.trip == nil)
        #expect(controller.tripReceivedAt == nil)
        #expect(controller.tripPath == nil)
        #expect(controller.recents.isEmpty)
        #expect(controller.selected == nil)
        #expect(controller.applied == .unknown)
    }
}

// MARK: - Spy

private actor LocationServiceSpy: DesktopLocationServicing {
    struct Start: Sendable {
        let destination: LocationTripDestination
        let mode: LocationTravelMode
    }

    struct Control: Sendable {
        let action: LocationTripControlAction
        let mode: LocationTravelMode?
    }

    struct Pin: Sendable {
        let id: UUID?
        let pinned: Bool?
    }

    struct Calls: Sendable {
        var starts: [Start] = []
        var controls: [Control] = []
        var teleports: [LocationCoordinates] = []
        var clears = 0
        var pins: [Pin] = []
        var deletes: [UUID] = []
    }

    private var recorded = Calls()
    private var location: AsyncThrowingStream<DesktopObserved<DesktopLocationReading>, any Error>.Continuation?
    private var trip: AsyncThrowingStream<DesktopObserved<LocationTripStatus>, any Error>.Continuation?
    private var tripPath: AsyncThrowingStream<DesktopObserved<LocationTripPath>, any Error>.Continuation?
    private var places: AsyncThrowingStream<DesktopObserved<LocationPlacesSnapshot>, any Error>.Continuation?

    func calls() -> Calls { recorded }

    func publishLocation(_ reading: DesktopLocationReading) { location?.yield(.value(reading)) }
    func publishTrip(_ status: LocationTripStatus) { trip?.yield(.value(status)) }
    func publishTripPath(_ path: LocationTripPath) { tripPath?.yield(.value(path)) }
    func publishPlaces(_ snapshot: LocationPlacesSnapshot) { places?.yield(.value(snapshot)) }

    func observeLocation(
        deviceID _: String
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopLocationReading>, any Error> {
        let pair = AsyncThrowingStream<DesktopObserved<DesktopLocationReading>, any Error>.makeStream()
        location = pair.continuation
        return pair.stream
    }

    func observeLocationTrip(
        deviceID _: String
    ) async -> AsyncThrowingStream<DesktopObserved<LocationTripStatus>, any Error> {
        let pair = AsyncThrowingStream<DesktopObserved<LocationTripStatus>, any Error>.makeStream()
        trip = pair.continuation
        return pair.stream
    }

    func observeLocationTripPath(
        deviceID _: String
    ) async -> AsyncThrowingStream<DesktopObserved<LocationTripPath>, any Error> {
        let pair = AsyncThrowingStream<DesktopObserved<LocationTripPath>, any Error>.makeStream()
        tripPath = pair.continuation
        return pair.stream
    }

    func observeLocationPlaces() async -> AsyncThrowingStream<DesktopObserved<LocationPlacesSnapshot>, any Error> {
        let pair = AsyncThrowingStream<DesktopObserved<LocationPlacesSnapshot>, any Error>.makeStream()
        places = pair.continuation
        return pair.stream
    }

    func searchLocationPlaces(query _: String, deviceID _: String, limit _: Int?) async throws -> [LocationPlace] {
        []
    }

    func teleport(deviceID _: String, coordinates: LocationCoordinates, place _: LocationPlace?) async throws {
        recorded.teleports.append(coordinates)
    }

    func clearLocation(deviceID _: String) async throws {
        recorded.clears += 1
    }

    func startLocationTrip(
        deviceID _: String,
        destination: LocationTripDestination,
        mode: LocationTravelMode
    ) async throws {
        recorded.starts.append(Start(destination: destination, mode: mode))
    }

    func controlLocationTrip(
        deviceID _: String,
        action: LocationTripControlAction,
        mode: LocationTravelMode?
    ) async throws {
        recorded.controls.append(Control(action: action, mode: mode))
    }

    func savePlace(_: LocationPlace, id: UUID?, pinned: Bool?) async throws {
        recorded.pins.append(Pin(id: id, pinned: pinned))
    }

    func setPlacePinned(id: UUID, pinned: Bool) async throws {
        recorded.pins.append(Pin(id: id, pinned: pinned))
    }

    func deletePlace(id: UUID) async throws {
        recorded.deletes.append(id)
    }
}

// MARK: - Fixtures

private let metadata = ResponseMetadata(protocolVersion: .current, correlationID: "location-test")

private func makePlace(_ name: String) throws -> LocationPlace {
    try LocationPlace(name: name, coordinates: LocationCoordinates(latitude: -23.55, longitude: -46.63))
}

private func makeSaved(_ name: String, pinned: Bool, usedAt: TimeInterval) throws -> SavedLocationPlace {
    let date = Date(timeIntervalSince1970: usedAt)
    return SavedLocationPlace(
        id: UUID(),
        name: name,
        coordinates: try LocationCoordinates(latitude: -23.55, longitude: -46.63),
        pinned: pinned,
        lastUsedAt: date,
        createdAt: date,
        updatedAt: date
    )
}

private func makeReadback(_ state: LocationAppliedState, place: LocationPlace?) throws -> LocationReadbackResult {
    LocationReadbackResult(
        deviceID: "ios:one",
        sessionID: "location-session",
        generation: 1,
        state: state,
        place: place,
        metadata: metadata
    )
}

private func makeTrip(
    _ phase: LocationTripPhase,
    mode: LocationTravelMode? = nil,
    destination: LocationPlace? = nil,
    pathRevision: UInt64? = nil,
    failure: LocationTripFailureReason? = nil
) -> LocationTripStatus {
    LocationTripStatus(
        deviceID: "ios:one",
        phase: phase,
        elapsedMilliseconds: 0,
        distanceMeters: 0,
        pathDistanceMeters: 1000,
        remainingMeters: 1000,
        fractionCompleted: 0,
        mode: mode,
        destination: destination,
        pathRevision: pathRevision,
        failureReason: failure,
        metadata: metadata
    )
}

private func makePath(
    revision: UInt64,
    points: [LocationCoordinates],
    destination: LocationPlace? = nil
) -> LocationTripPath {
    LocationTripPath(
        deviceID: "ios:one",
        pathRevision: revision,
        points: points,
        destination: destination,
        metadata: metadata
    )
}

@MainActor
private func eventually(
    attempts: Int = 20_000,
    _ predicate: @MainActor () async -> Bool
) async -> Bool {
    for _ in 0..<attempts {
        if await predicate() { return true }
        await Task.yield()
    }
    return false
}
