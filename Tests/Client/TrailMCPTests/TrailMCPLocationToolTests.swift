import Foundation
import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP location tool")
struct TrailMCPLocationToolTests {
    @Test("dispatches set and clear exactly once without preflight or semantic bounds")
    func exactDispatch() async throws {
        let setResult = LocationMutationResult(
            deviceID: locationDeviceID,
            sessionID: "session-location",
            generation: 4,
            mutation: .set,
            coordinates: try LocationCoordinates(latitude: -23.5505, longitude: -46.6333),
            metadata: locationMetadata
        )
        let clearResult = LocationMutationResult(
            deviceID: locationEnvironmentDeviceID,
            sessionID: "session-location",
            generation: 4,
            mutation: .clear,
            coordinates: nil,
            metadata: locationMetadata
        )
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.setLocation = { _, _, _, _ in setResult }
        handlers.clearLocation = { _ in clearResult }
        let client = FakeTrailMCPClient(handlers: handlers)
        let definition = try #require(
            LocationTool.definitions(
                client: client,
                environmentDeviceID: locationEnvironmentDeviceID
            ).routed
        )

        // Out-of-range values are structurally valid numbers. The real TrailClient owns bounds.
        let setCall = try await definition.handler([
            "operation": "set",
            "deviceId": .string(locationDeviceID),
            "latitude": 91,
            "longitude": 181,
        ])
        let clearCall = try await definition.handler(["operation": "clear"])

        let expectedSetContent = try Value(setResult)
        let expectedClearContent = try Value(clearResult)

        #expect(setCall.structuredContent == expectedSetContent)
        #expect(clearCall.structuredContent == expectedClearContent)
        let setContent = try #require(setCall.structuredContent?.objectValue)
        let clearContent = try #require(clearCall.structuredContent?.objectValue)
        #expect(setContent["deviceID"] == .string(locationDeviceID))
        #expect(setContent["sessionID"] == "session-location")
        #expect(setContent["deviceId"] == nil)
        #expect(setContent["sessionId"] == nil)
        #expect(setContent["coordinates"] != nil)
        #expect(clearContent["coordinates"] == nil)
        #expect(
            await client.invocations == [
                .setLocation(deviceID: locationDeviceID, latitude: 91, longitude: 181, place: nil),
                .clearLocation(deviceID: locationEnvironmentDeviceID),
            ])
    }

    @Test("advertises closed variants and the exact public Codable output")
    func schemasAndAnnotations() throws {
        let definition = try #require(
            LocationTool.unsplitDefinitions(
                client: FakeTrailMCPClient(),
                environmentDeviceID: nil
            ).first
        )
        let input = try #require(definition.tool.inputSchema.objectValue)
        let branches = try #require(input["oneOf"]?.arrayValue)

        #expect(input["$schema"] == .string(TrailMCPSchema.dialect))
        #expect(branches.count == 13)
        #expect(
            branches.allSatisfy {
                $0.objectValue?["additionalProperties"] == false
            })
        #expect(
            operationConstants(in: branches) == [
                "current", "search", "set", "clear", "places", "save_place", "delete_place",
                "start", "trip", "pause", "resume", "stop", "configure",
            ])
        #expect(
            try propertyKeys(of: branches[2]) == [
                "operation", "deviceId", "latitude", "longitude", "name", "detail", "placeId",
            ])
        #expect(
            try requiredKeys(of: branches[2]) == [
                "operation", "latitude", "longitude",
            ])
        #expect(try propertyKeys(of: branches[3]) == ["operation", "deviceId"])
        #expect(try requiredKeys(of: branches[3]) == ["operation"])
        // The places are shared by every device: their operations take no device.
        #expect(try propertyKeys(of: branches[4]) == ["operation"])

        let outputSchema = try #require(definition.tool.outputSchema)
        let output = try #require(outputSchema.objectValue)
        let outputBranches = try #require(output["anyOf"]?.arrayValue)
        #expect(output["$schema"] == .string(TrailMCPSchema.dialect))
        #expect(outputBranches.count == 5)
        #expect(outputBranches.allSatisfy { $0.objectValue?["additionalProperties"] == false })
        // LocationMutationResult has no custom CodingKeys. Direct model serialization is
        // intentionally `deviceID`/`sessionID`, not the spelling used by other result models.
        let mutation = outputBranches[0]
        #expect(
            try propertyKeys(of: mutation) == [
                "deviceID", "sessionID", "generation", "mutation", "coordinates", "metadata",
            ])
        #expect(
            try requiredKeys(of: mutation) == [
                "deviceID", "sessionID", "generation", "mutation", "metadata",
            ])

    }

    @Test("rejects invalid discriminants and branch shapes without calling the client")
    func structuralValidationPrecedesDispatch() async throws {
        let client = FakeTrailMCPClient()
        let definition = try #require(
            LocationTool.definitions(
                client: client,
                environmentDeviceID: locationDeviceID
            ).routed
        )
        let invalidArguments: [[String: Value]] = [
            [:],
            ["operation": "travel"],
            ["operation": "set", "latitude": 1],
            ["operation": "set", "latitude": "north", "longitude": 2],
            ["operation": "clear", "latitude": 1],
            ["operation": "clear", "token": "secret"],
            ["operation": "places", "deviceId": "ios:one"],
            ["operation": "save_route", "name": "Loop"],
            ["operation": "start"],
            ["operation": "start", "mode": "car"],
            ["operation": "start", "mode": "car", "query": "park", "placeId": "I1"],
            ["operation": "start", "routeId": "x", "mode": "car", "query": "park"],
            ["operation": "start", "mode": "car", "query": "park", "speedMultiplier": 5],
            ["operation": "pause", "loops": true],
            ["operation": "pause", "mode": "car"],
            ["operation": "configure"],
            ["operation": "search"],
            ["operation": "set", "latitude": 1, "longitude": 2, "detail": "Street"],
            ["operation": "rewind"],
        ]

        for arguments in invalidArguments {
            await #expect(throws: (any Error).self) {
                _ = try await definition.handler(arguments)
            }
        }
        // The place tools publish no operation and reject a missing or malformed id.
        let published = LocationTool.definitions(client: client, environmentDeviceID: locationDeviceID)
        let delete = try #require(published.first { $0.tool.name == "delete_location_place" })
        for arguments: [String: Value] in [
            [:],
            ["id": "not-a-uuid"],
            ["operation": "delete_place", "id": "11111111-2222-3333-4444-555555555555"],
        ] {
            await #expect(throws: (any Error).self) {
                _ = try await delete.handler(arguments)
            }
        }
        #expect(await client.invocations.isEmpty)
    }

    @Test("places, readback, and trip operations dispatch once with the exact arguments")
    func extendedDispatch() async throws {
        let client = makeExtendedLocationClient()
        let published = LocationTool.definitions(
            client: client,
            environmentDeviceID: locationEnvironmentDeviceID
        )
        let definition = try #require(published.routed)
        let save = try #require(published.first { $0.tool.name == "save_location_place" })
        let delete = try #require(published.first { $0.tool.name == "delete_location_place" })
        let placeID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

        for (target, arguments): (TrailMCPToolDefinition, [String: Value]) in [
            (definition, ["operation": "current", "deviceId": .string(locationDeviceID)]),
            (definition, ["operation": "places"]),
            (save, ["name": "Home", "latitude": -23.5, "longitude": -46.6]),
            (delete, ["id": .string(placeID.uuidString)]),
            (definition, ["operation": "search", "query": "park", "limit": 3]),
            (save, ["id": .string(placeID.uuidString), "pinned": true]),
            (definition, ["operation": "start", "query": "Ibirapuera", "mode": "car"]),
            (definition, ["operation": "trip"]),
            (definition, ["operation": "configure", "mode": "walk"]),
        ] {
            let result = try await target.handler(arguments)
            #expect(result.isError == false)
        }

        #expect(
            await client.invocations == [
                .currentLocation(deviceID: locationDeviceID),
                .locationPlaces,
                .saveLocationPlace(
                    id: nil,
                    name: "Home",
                    detail: nil,
                    coordinates: try LocationCoordinates(latitude: -23.5, longitude: -46.6),
                    placeID: nil,
                    pinned: nil
                ),
                .deleteLocationPlace(id: placeID),
                .searchLocationPlaces(query: "park", deviceID: nil, limit: 3),
                .setLocationPlacePinned(id: placeID, pinned: true),
                .startLocationTrip(
                    deviceID: locationEnvironmentDeviceID,
                    destination: .query("Ibirapuera"),
                    mode: .car
                ),
                .locationTrip(deviceID: locationEnvironmentDeviceID),
                .controlLocationTrip(
                    deviceID: locationEnvironmentDeviceID,
                    action: .configure,
                    mode: .walk
                ),
            ])
    }

    @Test("every output conforms to the closed output schema, with ISO 8601 place dates")
    func outputsConform() async throws {
        let definition = try #require(
            LocationTool.definitions(
                client: makeExtendedLocationClient(),
                environmentDeviceID: locationEnvironmentDeviceID
            ).routed
        )
        let schema = try #require(definition.tool.outputSchema)

        for arguments: [String: Value] in [
            ["operation": "current"],
            ["operation": "places"],
            ["operation": "trip"],
            ["operation": "search", "query": "park"],
        ] {
            #expect(
                TrailMCPSchemaConformance.violations(
                    of: .object(arguments),
                    against: definition.tool.inputSchema
                ) == []
            )
            let output = try #require(try await definition.handler(arguments).structuredContent)
            #expect(TrailMCPSchemaConformance.violations(of: output, against: schema) == [])
        }

        let library = try #require(
            try await definition.handler(["operation": "places"]).structuredContent
        )
        let place = try #require(library.objectValue?["places"]?.arrayValue?.first?.objectValue)
        #expect(place["createdAt"] == "2026-10-28T12:00:00Z")
        #expect(library.objectValue?["routes"] == nil)
    }

    private func properties(of schema: Value) throws -> [String: Value] {
        try #require(schema.objectValue?["properties"]?.objectValue)
    }

    private func propertyKeys(of schema: Value) throws -> Set<String> {
        Set(try properties(of: schema).keys)
    }

    private func requiredKeys(of schema: Value) throws -> Set<String> {
        let values = try #require(schema.objectValue?["required"]?.arrayValue)
        return Set(try values.map { try #require($0.stringValue) })
    }

    private func operationConstants(in branches: [Value]) -> [String] {
        branches.compactMap {
            $0.objectValue?["properties"]?.objectValue?["operation"]?
                .objectValue?["const"]?.stringValue
        }
    }
}

private let locationDeviceID = "ios-simulator:location-device"
private let locationEnvironmentDeviceID = "ios-simulator:location-environment"
private let locationMetadata = ResponseMetadata(
    protocolVersion: .current,
    correlationID: "mcp-location-test"
)

private func makeExtendedLocationClient() -> FakeTrailMCPClient {
    let created = Date(timeIntervalSince1970: 1_793_188_800)  // 2026-10-28T12:00:00Z
    let library = LocationPlacesSnapshot(
        places: [
            SavedLocationPlace(
                id: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
                name: "Home",
                coordinates: try! LocationCoordinates(latitude: -23.5, longitude: -46.6),
                createdAt: created,
                updatedAt: created
            )
        ],
        metadata: locationMetadata
    )
    var handlers = FakeTrailMCPClient.Handlers()
    handlers.currentLocation = { deviceID in
        LocationReadbackResult(
            deviceID: deviceID,
            sessionID: "session-location",
            generation: 4,
            state: .set(
                coordinates: try LocationCoordinates(latitude: -23.5, longitude: -46.6),
                provenance: .trip,
                revision: 9
            ),
            metadata: locationMetadata
        )
    }
    handlers.locationSearch = { _ in
        LocationSearchResult(
            places: [
                LocationPlace(
                    name: "Parque Ibirapuera",
                    detail: "Sao Paulo",
                    coordinates: try LocationCoordinates(latitude: -23.58, longitude: -46.66),
                    placeID: "I123"
                )
            ],
            metadata: locationMetadata
        )
    }
    handlers.locationPlaces = { library }
    handlers.locationPlacesMutation = { library }
    handlers.locationTrip = { deviceID in
        LocationTripStatus(
            deviceID: deviceID,
            phase: .playing,
            currentSegmentIndex: 0,
            currentCoordinates: try LocationCoordinates(latitude: -23.55, longitude: -46.65),
            elapsedMilliseconds: 1_200,
            distanceMeters: 300,
            pathDistanceMeters: 14_800,
            remainingMeters: 14_500,
            remainingSeconds: 580,
            fractionCompleted: 0.02,
            mode: .bike,
            effectiveSpeedMetersPerSecond: 25,
            destination: LocationPlace(
                name: "Home",
                coordinates: try LocationCoordinates(latitude: -23.6, longitude: -46.7)
            ),
            pathRevision: 3,
            metadata: locationMetadata
        )
    }
    return FakeTrailMCPClient(handlers: handlers)
}
