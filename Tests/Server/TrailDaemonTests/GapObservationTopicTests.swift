import Foundation
import Synchronization
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools
import TrailAPITypes
@testable import TrailDaemon

/// Network condition and location topics (protocol 1.78).
@Suite("Network condition and location observation topics", .timeLimit(.minutes(1)))
struct GapObservationTopicTests {
    @Test("The topics are registered with their scope")
    func registered() throws {
        let (application, _) = try Self.makeApplication()
        let registry = ObservationTopicRegistry.standard(application: application)
        let expected: [(String, ObservationTopicDescriptor.Scope)] = [
            ("networkCondition", .device),
            ("hostCameras", .device),
            ("screenGeometry", .device),
            ("location", .device),
            ("locationPlaces", .global),
            ("locationTripPath", .device),
            ("deepLinks", .global),
            ("appDataSources", .device),
            ("appDataContent", .device),
            ("appDataTable", .device),
        ]
        for (name, scope) in expected {
            let descriptor = try #require(registry.descriptor(named: name))
            #expect(descriptor.topicClass == .state)
            #expect(descriptor.scope == scope)
        }
    }

    @Test("A condition change through the daemon signals, even when it fails")
    func conditionSignals() async throws {
        let (application, _) = try Self.makeApplication()
        let changes = application.networkConditionChanges()
        // No such traffic: the clear fails, the signal still fires and the re-read drops it.
        _ = try? await application.clearNetworkCondition(trafficID: "missing-traffic")
        var iterator = changes.makeAsyncIterator()
        #expect(await iterator.next() != nil)
    }

    @Test("A turn through the daemon signals that device's screen geometry, even when it fails")
    func orientationSignalsScreenGeometry() async throws {
        let (application, deviceID) = try Self.makeApplication()
        let changes = application.observeScreenGeometryChanges(deviceID: deviceID, owner: try Self.owner())
        _ = try? await application.changeDeviceOrientation(
            deviceID: deviceID,
            owner: try Self.owner(),
            orientation: .landscapeLeft
        )
        var iterator = changes.makeAsyncIterator()
        #expect(await iterator.next() != nil)
    }

    @Test("An unchanged screen geometry answers the reading already emitted")
    func screenGeometryMemory() throws {
        let memory = ScreenGeometryObservationMemory()
        let first = try Self.screenInfo(capturedAt: 1, width: 402, height: 874)
        #expect(memory.settle(first) == first)
        #expect(memory.settle(try Self.screenInfo(capturedAt: 2, width: 402, height: 874)) == first)
        let turned = try Self.screenInfo(capturedAt: 3, width: 874, height: 402)
        #expect(memory.settle(turned) == turned)
    }

    private static func screenInfo(
        capturedAt: UInt64,
        width: Double,
        height: Double
    ) throws -> Components.Schemas.ScreenInfoResponse {
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "screen-geometry-memory")
        return try DaemonWireMapper.screenInfo(
            ScreenInfo(
                deviceID: deviceID,
                geometry: ScreenGeometry(
                    viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: width, height: height),
                    pixelSize: nil,
                    scale: 3,
                    devicePhysicalOrientation: nil,
                    display: nil
                ),
                sessionID: "session",
                generation: 1,
                capturedAtMonotonicNanoseconds: capturedAt
            ),
            correlationID: "observation",
            protocolVersion: .current
        )
    }

    @Test("A location set or cleared through the daemon signals that device")
    func locationSignals() async throws {
        let (application, deviceID) = try Self.makeApplication()
        let changes = application.locationChanges(deviceID: deviceID)
        _ = try? await application.clearLocation(deviceID: deviceID, owner: try Self.owner())
        var iterator = changes.makeAsyncIterator()
        #expect(await iterator.next() != nil)
    }

    @Test("A trip status of the device signals its location")
    func tripSignalsLocation() async throws {
        let (application, deviceID) = try Self.makeApplication()
        let changes = application.locationChanges(deviceID: deviceID)
        // The relay subscribes to the trip board in a task of its own: publish until it hears.
        let heard = Task {
            var iterator = changes.makeAsyncIterator()
            return await iterator.next() != nil
        }
        // (The suite's time limit is the net if it never hears.)
        let done = Mutex(false)
        let publisher = Task {
            while !done.withLock({ $0 }) {
                application.locationTripStates.publish(LocationTripStatus(phase: .playing), for: deviceID)
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
        defer { publisher.cancel() }
        let wasHeard = await heard.value
        done.withLock { $0 = true }
        #expect(wasHeard)
    }

    @Test("A places change through the daemon signals")
    func placesSignal() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-places-topic-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (application, _) = try Self.makeApplication(dataDirectory: directory)
        let changes = application.locationPlacesChanges()
        _ = try? await application.deleteLocationPlace(id: UUID())
        var iterator = changes.makeAsyncIterator()
        #expect(await iterator.next() != nil)
    }

    @Test("A pin changes only the pin of the stored place; an unknown id is the caller's mistake")
    func pinKeepsTheStoredPlace() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-places-pin-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (application, _) = try Self.makeApplication(dataDirectory: directory)
        let id = UUID()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let coordinates = try LocationCoordinates(latitude: -23.5, longitude: -46.6)
        _ = try await application.upsertLocationPlace(try SavedLocationPlace(
            id: id, name: "Old", detail: nil, coordinates: coordinates, placeID: nil,
            pinned: false, lastUsedAt: now, createdAt: now, updatedAt: now
        ))
        // Another client renamed it after this one read the list: the pin must not bring "Old" back.
        _ = try await application.upsertLocationPlace(try SavedLocationPlace(
            id: id, name: "New", detail: "Detail", coordinates: coordinates, placeID: "resolver-1",
            pinned: false, lastUsedAt: now, createdAt: now, updatedAt: now
        ))
        let pinned = try await application.setLocationPlacePinned(id: id, pinned: true)
        let place = try #require(pinned.places.first { $0.id == id })
        #expect(place.pinned)
        #expect(place.name == "New")
        #expect(place.detail == "Detail")
        #expect(place.placeID == "resolver-1")

        let error = await #expect(throws: TrailError.self) {
            try await application.setLocationPlacePinned(id: UUID(), pinned: true)
        }
        #expect(error?.code == .invalidArgument)
    }

    @Test("A Deep Link saved or deleted through the daemon signals that application")
    func deepLinksSignal() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-deep-links-topic-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (application, _) = try Self.makeApplication(dataDirectory: directory)
        let changes = application.deepLinkChanges(applicationID: "dev.trail.Sample")
        _ = try? await application.deleteSavedDeepLink(applicationID: "dev.trail.Sample", linkID: "missing")
        var iterator = changes.makeAsyncIterator()
        #expect(await iterator.next() != nil)
    }

    @Test("The appDataTable parameters are validated before the subscription")
    func appDataTableParameters() throws {
        let key = ObservationKey(
            topic: "appDataTable",
            parameters: ["applicationId": "dev.trail.Sample", "sourceId": "Documents/a.sqlite", "table": "t", "offset": "x"]
        )
        #expect(throws: TrailError.self) {
            _ = try ObservationTopicRegistry.appDataTableRequest(applicationID: "dev.trail.Sample", key: key)
        }
        let valid = ObservationKey(
            topic: "appDataTable",
            parameters: ["applicationId": "dev.trail.Sample", "sourceId": "Documents/a.sqlite", "table": "t", "offset": "50"]
        )
        let request = try ObservationTopicRegistry.appDataTableRequest(applicationID: "dev.trail.Sample", key: valid)
        #expect(request.offset == 50)
        #expect(request.includeInternal == false)
    }

    private static func owner() throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .unknown,
            clientInstanceID: "gap-topic-test",
            operation: "tools.location.test",
            correlationID: "gap-topic-test"
        )
    }

    private static func makeApplication(
        dataDirectory: URL? = nil
    ) throws -> (application: DaemonApplication, deviceID: DeviceID) {
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: UUID().uuidString)
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .simulator,
            name: "Gap iPhone",
            runtime: "iOS Test",
            observedState: .started,
            bootIdentity: UUID().uuidString,
            observedMonotonicNanoseconds: 1
        )
        let clock = FakeRuntimeClock(now: 1_000)
        let service = try DaemonRuntimeService(
            daemonBootID: UUID().uuidString,
            adapters: [FakeSessionAdapter(devices: [device])],
            clock: clock,
            idGenerator: FakeIDGenerator()
        )
        let application = if let dataDirectory {
            DaemonApplication(runtimeService: service, screenStreamClock: clock, productDataDirectory: dataDirectory)
        } else {
            DaemonApplication(runtimeService: service, screenStreamClock: clock)
        }
        return (application, deviceID)
    }
}
