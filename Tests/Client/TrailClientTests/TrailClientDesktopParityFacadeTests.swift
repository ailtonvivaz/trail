import Foundation
import Testing
@testable import TrailClient

@Suite("TrailClient Desktop parity façade")
struct TrailClientDesktopParityFacadeTests {
    @Test("Device-scoped operations reject a missing client identity before daemon discovery")
    func missingClientIdentityFailsClosed() async {
        let client = makeParityClient(clientInstanceID: "")

        await expectInvalidArgument(field: "clientInstanceId") {
            try await client.currentLocation(deviceID: parityDeviceID)
        }
    }

    @Test("Application icon validates target and canonical revision before daemon discovery")
    func applicationIconValidatesIdentityAndRevision() async {
        let client = makeParityClient()

        await expectInvalidArgument(field: "applicationId") {
            try await client.applicationIcon(
                deviceID: parityDeviceID,
                applicationID: "com.example. invalid"
            )
        }
        await expectInvalidArgument(field: "revisionHint") {
            try await client.applicationIcon(
                deviceID: parityDeviceID,
                applicationID: parityApplicationID,
                revisionHint: String(repeating: "A", count: 64)
            )
        }
        await expectInvalidArgument(field: "revisionHint") {
            try await client.applicationIcon(
                deviceID: parityDeviceID,
                applicationID: parityApplicationID,
                revisionHint: String(repeating: "٠", count: 32)
            )
        }
    }

    @Test("Saved Deep Links reject noncanonical application, URL, name, and link identities")
    func savedDeepLinksValidateCanonicalInputs() async {
        let client = makeParityClient()

        await expectInvalidArgument(field: "applicationId") {
            try await client.savedDeepLinks(applicationID: "com.example. invalid")
        }
        await expectInvalidArgument(field: "name") {
            try await client.saveDeepLink(
                applicationID: parityApplicationID,
                name: "  Settings  ",
                url: URL(string: "sample://settings")!
            )
        }
        await expectInvalidArgument(field: "url") {
            try await client.saveDeepLink(
                applicationID: parityApplicationID,
                name: "Settings",
                url: URL(string: "settings/profile")!
            )
        }
        await expectInvalidArgument(field: "linkId") {
            try await client.deleteSavedDeepLink(
                applicationID: parityApplicationID,
                linkID: "link/one"
            )
        }
    }

    @Test("Location mutations reject invalid dates before daemon discovery")
    func locationMutationsValidatePlaceValues() async throws {
        let client = makeParityClient()
        let coordinates = try LocationCoordinates(latitude: -23.5505, longitude: -46.6333)
        let createdAt = Date(timeIntervalSince1970: 20)
        let updatedAt = Date(timeIntervalSince1970: 10)
        let invalidPlace = SavedLocationPlace(
            id: UUID(),
            name: "São Paulo",
            coordinates: coordinates,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
        await expectInvalidArgument(field: "updatedAt") {
            try await client.upsertLocationPlace(invalidPlace)
        }
    }

    @Test("Location trip validates destinations and action-specific mode")
    func locationTripValidatesConfiguration() async throws {
        let client = makeParityClient()

        await expectInvalidArgument(field: "deviceId") {
            try await client.openLocationTripObservation(deviceID: " invalid-device")
        }
        await expectInvalidArgument(field: "destination.query") {
            try await client.startLocationTrip(
                deviceID: parityDeviceID,
                destination: .query("  "),
                mode: .car
            )
        }
        await expectInvalidArgument(field: "query") {
            try await client.searchLocationPlaces(query: "")
        }
        await expectInvalidArgument(field: "limit") {
            try await client.searchLocationPlaces(query: "park", limit: 11)
        }
        await expectInvalidArgument(field: "action") {
            try await client.controlLocationTrip(
                deviceID: parityDeviceID,
                action: .pause,
                mode: .walk
            )
        }
        await expectInvalidArgument(field: "mode") {
            try await client.controlLocationTrip(
                deviceID: parityDeviceID,
                action: .configure
            )
        }
    }

    @Test("Network rich models preserve body integrity and canonical conditioner profiles")
    func networkRichModelsValidateIntegrityAndProfiles() throws {
        let data = Data("body".utf8)
        let reference = try NetworkBodyReference(
            sha256: "230d8358dc8e8890b4c58deeb62912ee2f20357ae92a5cc861b98e68fe31acb5",
            byteCount: data.count,
            capturedCount: data.count,
            mediaType: "text/plain",
            charset: "utf-8",
            truncated: false
        )
        let result = try NetworkBodyReadResult(
            trafficID: "capture-one",
            reference: reference,
            data: data,
            protocolVersion: .current
        )
        let wifi = try NetworkCondition.preset(.wifi)

        #expect(result.data == data)
        #expect(wifi.downKbps == 40_000)
        #expect(wifi.latencyMilliseconds == 2)
        #expect(throws: TrailClientError.self) {
            try NetworkCondition(
                profile: .wifi,
                downKbps: 1,
                upKbps: 1,
                latencyMilliseconds: 1
            )
        }
    }

    @Test("Network rich façades reject invalid capture identity and backfill limits")
    func networkRichFacadeValidatesRequests() async {
        let client = makeParityClient()

        await expectInvalidArgument(field: "trafficId") {
            try await client.exportNetworkHAR(trafficID: " capture-one")
        }
        await expectInvalidArgument(field: "limit") {
            try await client.readNetworkEventBackfill(trafficID: "capture-one", limit: 0)
        }
    }
}

private let parityDeviceID = "ios-simulator:11111111-2222-3333-4444-555555555555"
private let parityApplicationID = "com.example.Sample"

private func makeParityClient(clientInstanceID: String = "test-desktop-parity") -> TrailClient {
    TrailClient(
        configuration: TrailClientConfiguration(
            dataDirectory: URL(
                fileURLWithPath: "/tmp/trail-client-desktop-parity-tests",
                isDirectory: true
            ),
            daemonExecutable: URL(fileURLWithPath: "/dev/null"),
            ensureTimeoutNanoseconds: 1
        ),
        clientKind: .test,
        clientInstanceID: clientInstanceID
    )
}

private func expectInvalidArgument<Result: Sendable>(
    field: String,
    operation: () async throws -> Result
) async {
    do {
        _ = try await operation()
        Issue.record("Expected an invalid-argument error for \(field).")
    } catch let error as TrailClientError {
        #expect(error.code == .invalidArgument)
        #expect(error.details.contains(.init(key: "field", value: field)))
    } catch {
        Issue.record("Unexpected error for \(field): \(error)")
    }
}
