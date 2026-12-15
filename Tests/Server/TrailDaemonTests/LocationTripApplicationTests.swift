import Foundation
import Synchronization
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools
@testable import TrailDaemon

/// The daemon side of the Location trip: search through the injected geo service, the topic that
/// carries the road, and a stop that also ends a trip still being planned.
@Suite("Location trips in the daemon application", .timeLimit(.minutes(1)))
struct LocationTripApplicationTests {
    private final class FakeGeo: LocationGeoService {
        let places: [LocationPlace]
        let failure: LocationGeoError?
        private let requests = Mutex<[(query: String, near: LocationCoordinates?, limit: Int)]>([])

        init(places: [LocationPlace] = [], failure: LocationGeoError? = nil) {
            self.places = places
            self.failure = failure
        }

        var recorded: [(query: String, near: LocationCoordinates?, limit: Int)] {
            requests.withLock { $0 }
        }

        func searchPlaces(_ query: String, near: LocationCoordinates?, limit: Int) async throws -> [LocationPlace] {
            requests.withLock { $0.append((query, near, limit)) }
            if let failure { throw failure }
            return places
        }

        func describe(_ coordinates: LocationCoordinates) async throws -> LocationPlace? { nil }

        func resolve(placeID: String) async throws -> LocationPlace {
            throw LocationGeoError.placeNotFound
        }

        func roadPath(
            from origin: LocationCoordinates,
            to destination: LocationPlace,
            transport: LocationRoadTransport
        ) async throws -> LocationRoadPath {
            throw LocationGeoError.noRoute
        }
    }

    private final class GatedDescribeGeo: LocationGeoService {
        private let state = Mutex<(describing: Bool, gate: CheckedContinuation<Void, Never>?, released: Bool)>(
            (false, nil, false)
        )

        func waitUntilDescribing() async {
            while !state.withLock({ $0.describing }) { await Task.yield() }
        }

        func release() {
            let gate = state.withLock { state -> CheckedContinuation<Void, Never>? in
                state.released = true
                defer { state.gate = nil }
                return state.gate
            }
            gate?.resume()
        }

        func describe(_ coordinates: LocationCoordinates) async throws -> LocationPlace? {
            await withCheckedContinuation { continuation in
                let resumeNow = state.withLock { state -> Bool in
                    state.describing = true
                    if state.released { return true }
                    state.gate = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
            return nil
        }

        func searchPlaces(_ query: String, near: LocationCoordinates?, limit: Int) async throws -> [LocationPlace] { [] }

        func resolve(placeID: String) async throws -> LocationPlace {
            throw LocationGeoError.placeNotFound
        }

        func roadPath(
            from origin: LocationCoordinates,
            to destination: LocationPlace,
            transport: LocationRoadTransport
        ) async throws -> LocationRoadPath {
            throw LocationGeoError.noRoute
        }
    }

    /// A road that always exists: two points from the origin to the destination.
    private final class RoadGeo: LocationGeoService {
        func describe(_ coordinates: LocationCoordinates) async throws -> LocationPlace? { nil }

        func searchPlaces(_ query: String, near: LocationCoordinates?, limit: Int) async throws -> [LocationPlace] { [] }

        func resolve(placeID: String) async throws -> LocationPlace {
            throw LocationGeoError.placeNotFound
        }

        func roadPath(
            from origin: LocationCoordinates,
            to destination: LocationPlace,
            transport: LocationRoadTransport
        ) async throws -> LocationRoadPath {
            LocationRoadPath(points: [origin, destination.coordinates], distanceMeters: 1_500, transport: transport)
        }
    }

    /// The Simulator's location, with a gate the test arms to hold the next set on the device (a
    /// trip's first step) until it releases it.
    private final class GatedLocationProvider: LocationToolProvider {
        let providerID = "fake-ios-location"
        let namespace = DeviceNamespace.iOSSimulator
        private let state = Mutex<(
            armed: Bool, held: Bool, gate: CheckedContinuation<Void, Never>?, applied: [LocationCoordinates]
        )>((false, false, nil, []))

        var applied: [LocationCoordinates] { state.withLock { $0.applied } }

        func armGate() { state.withLock { $0.armed = true } }

        func waitUntilHeld() async {
            while !state.withLock({ $0.held }) { await Task.yield() }
        }

        func release() {
            let gate = state.withLock { state -> CheckedContinuation<Void, Never>? in
                defer { state.gate = nil }
                return state.gate
            }
            gate?.resume()
        }

        func capabilities(for _: ToolSessionContext) async throws -> [ToolCapabilityAvailability] {
            [
                ToolCapabilityAvailability(
                    id: .location,
                    status: .ready,
                    operations: [ToolOperationAvailability(id: "current", status: .ready)]
                ),
            ]
        }

        func setLocation(_ coordinates: LocationCoordinates, for _: ToolSessionContext) async throws {
            await withCheckedContinuation { continuation in
                let holds = state.withLock { state -> Bool in
                    guard state.armed else { return false }
                    state.armed = false
                    state.held = true
                    state.gate = continuation
                    return true
                }
                if !holds { continuation.resume() }
            }
            state.withLock { $0.applied.append(coordinates) }
        }

        func clearLocation(for _: ToolSessionContext) async throws {}
    }

    @Test("The road topic is registered as a device state topic")
    func pathTopicRegistered() throws {
        let (application, _) = try Self.makeApplication()
        let registry = ObservationTopicRegistry.standard(application: application)
        let descriptor = try #require(registry.descriptor(named: "locationTripPath"))
        #expect(descriptor.topicClass == .state)
        #expect(descriptor.scope == .device)
    }

    @Test("Search trims the query, clamps the limit to 10 and returns the geo service's places")
    func searchGoesThroughTheGeoService() async throws {
        let place = try LocationPlace(
            name: "Congonhas",
            coordinates: LocationCoordinates(latitude: -23.626, longitude: -46.656),
            placeID: "geo-1"
        )
        let geo = FakeGeo(places: [place])
        let (application, _) = try Self.makeApplication(geo: geo)

        let found = try await application.searchLocationPlaces(
            query: "  airport  ",
            deviceID: nil,
            limit: 99,
            owner: try Self.owner()
        )

        #expect(found == [place])
        #expect(geo.recorded.map(\.query) == ["airport"])
        #expect(geo.recorded.map(\.limit) == [10])
        #expect(geo.recorded.first?.near == nil)
    }

    @Test("An empty query is an invalid argument and never reaches the geo service")
    func emptyQueryIsRefused() async throws {
        let geo = FakeGeo()
        let (application, _) = try Self.makeApplication(geo: geo)

        await #expect(throws: TrailError.self) {
            _ = try await application.searchLocationPlaces(
                query: "   ",
                deviceID: nil,
                limit: 5,
                owner: try Self.owner()
            )
        }
        #expect(geo.recorded.isEmpty)
    }

    @Test("A host with no geo service answers location_geo_unavailable")
    func noGeoServiceIsUnavailable() async throws {
        let (application, _) = try Self.makeApplication()

        let error = await Self.failure { _ = try await application.searchLocationPlaces(
            query: "airport",
            deviceID: nil,
            limit: 5,
            owner: try Self.owner()
        ) }

        #expect(error?.code == .capabilityUnavailable)
        #expect(error?.details.contains(.init(key: "reason", value: "location_geo_unavailable")) == true)
    }

    @Test("A throttled map service is retryable with its own reason")
    func throttledIsRetryable() async throws {
        let (application, _) = try Self.makeApplication(geo: FakeGeo(failure: .throttled))

        let error = await Self.failure { _ = try await application.searchLocationPlaces(
            query: "airport",
            deviceID: nil,
            limit: 5,
            owner: try Self.owner()
        ) }

        #expect(error?.retryable == true)
        #expect(error?.details.contains(.init(key: "reason", value: "location_geo_throttled")) == true)
    }

    @Test("Stop without a trip is refused; with a road still being traced it ends the routing")
    func stopEndsARoutingTrip() async throws {
        let (application, deviceID) = try Self.makeApplication()

        let refusal = await Self.failure { _ = try await application.controlLocationTrip(
            deviceID: deviceID,
            control: .stop
        ) }
        #expect(refusal?.code == .invalidArgument)

        application.locationTripStates.publish(
            LocationTripStatus(phase: .routing, mode: .car),
            for: deviceID
        )
        let status = try await application.controlLocationTrip(deviceID: deviceID, control: .stop)

        #expect(status.phase == .stopped)
        #expect(status.mode == .car)
        #expect(application.locationTripStates.latest(for: deviceID)?.phase == .stopped)
    }

    @Test("A teleport still describing its point is superseded by a newer action and never applies")
    func teleportSupersededDuringReverseGeocode() async throws {
        let geo = GatedDescribeGeo()
        let (application, deviceID) = try Self.makeApplication(geo: geo)
        let owner = try Self.owner()
        let coordinates = try LocationCoordinates(latitude: -23.55, longitude: -46.63)

        let teleport = Task {
            await Self.failure {
                _ = try await application.setLocation(
                    deviceID: deviceID,
                    coordinates: coordinates,
                    place: nil,
                    owner: owner
                )
            }
        }
        await geo.waitUntilDescribing()
        // A newer action (its own outcome does not matter here) takes the device.
        _ = await Self.failure { _ = try await application.clearLocation(deviceID: deviceID, owner: owner) }
        geo.release()

        let error = await teleport.value
        #expect(error?.details.contains(.init(key: "reason", value: "location_superseded")) == true)
    }

    @Test("A teleport while a trip's first step is on the device wins: the trip never plays nor fails")
    func teleportDuringTripOpenWins() async throws {
        let provider = GatedLocationProvider()
        let (application, deviceID) = try Self.makeApplication(geo: RoadGeo(), toolProviders: [provider])
        let owner = try Self.owner()
        let origin = try LocationCoordinates(latitude: -23.55, longitude: -46.63)
        let destination = try LocationCoordinates(latitude: -23.56, longitude: -46.65)
        let teleportPoint = try LocationCoordinates(latitude: -22.90, longitude: -43.17)
        _ = try await application.setLocation(deviceID: deviceID, coordinates: origin, place: nil, owner: owner)

        provider.armGate()
        let trip = Task {
            await Self.failure {
                _ = try await application.startLocationTrip(
                    deviceID: deviceID,
                    destination: .coordinates(destination),
                    mode: .car,
                    owner: owner
                )
            }
        }
        await provider.waitUntilHeld()
        let tripEpoch = await application.locationActionEpochForTesting(deviceID)
        let teleport = Task {
            try await application.setLocation(deviceID: deviceID, coordinates: teleportPoint, place: nil, owner: owner)
        }
        // The teleport moves the epoch at once, then waits for the open (it holds the lease).
        while await application.locationActionEpochForTesting(deviceID) == tripEpoch {
            try await Task.sleep(for: .milliseconds(1))
        }
        provider.release()

        let tripError = await trip.value
        _ = try await teleport.value
        #expect(tripError?.details.contains(.init(key: "reason", value: "location_superseded")) == true)
        let phase = application.locationTripStates.latest(for: deviceID)?.phase
        #expect(phase != .playing)
        #expect(phase != .failed)
        #expect(provider.applied.last == teleportPoint)
        let current = try await application.currentLocation(deviceID: deviceID, owner: owner)
        guard case let .set(coordinates, _, _, _) = current.state else {
            Issue.record("Expected the teleport's point, got \(current.state)")
            return
        }
        #expect(coordinates == teleportPoint)
    }

    @Test("Stopping a device empties its road topic")
    func deviceStopClearsTheRoad() async throws {
        let (application, deviceID) = try Self.makeApplication()
        let road = try DaemonLocationTripPathState(
            pathRevision: 1,
            points: [
                LocationCoordinates(latitude: -23.55, longitude: -46.63),
                LocationCoordinates(latitude: -23.56, longitude: -46.64),
            ],
            destination: nil
        )
        application.locationTripPathStates.publish(road, for: deviceID)
        #expect(application.locationTripPathStates.latest(for: deviceID) == road)

        _ = try await application.stopDevice(deviceID: deviceID)

        #expect(application.locationTripPathStates.latest(for: deviceID) == .empty)
    }

    private static func failure(_ body: () async throws -> Void) async -> TrailError? {
        do {
            try await body()
            return nil
        } catch let error as TrailError {
            return error
        } catch {
            return nil
        }
    }

    private static func owner() throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .unknown,
            clientInstanceID: "location-trip-test",
            operation: "tools.location.test",
            correlationID: "location-trip-test"
        )
    }

    private static func makeApplication(
        geo: (any LocationGeoService)? = nil,
        toolProviders: [any ToolProvider] = []
    ) throws -> (application: DaemonApplication, deviceID: DeviceID) {
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: UUID().uuidString)
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .simulator,
            name: "Trip iPhone",
            runtime: "iOS Test",
            observedState: .started,
            bootIdentity: UUID().uuidString,
            observedMonotonicNanoseconds: 1
        )
        let clock = FakeRuntimeClock(now: 1_000)
        let service = try DaemonRuntimeService(
            daemonBootID: UUID().uuidString,
            adapters: [FakeSessionAdapter(devices: [device])],
            toolProviders: toolProviders,
            clock: clock,
            idGenerator: FakeIDGenerator()
        )
        let application = DaemonApplication(
            runtimeService: service,
            screenStreamClock: clock,
            locationGeo: geo
        )
        return (application, deviceID)
    }
}
