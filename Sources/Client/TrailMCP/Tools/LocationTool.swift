import Foundation
import MCP
import TrailClient

enum LocationTool {
    private static let toolName = "trail_location"

    /// Published as separate tools so each one's annotations hold for every operation it accepts.
    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        withoutOperation(
            ["save_location_place", "delete_location_place"],
            in: TrailMCPToolSplitter.split(
            only: unsplitDefinitions(client: client, environmentDeviceID: environmentDeviceID),
            into: [
                .readOnly(
                    name: "get_location",
                    title: "Get location",
                    description: "Reads location on one device: current (its simulated location and the place titling it), places (recent and pinned places), trip (its trip: phase, remaining distance and time, destination) or search (find places by text, ranked near the device). Change it with set_location.",
                    operations: ["current", "places", "trip", "search"],
                    // readback, places, trip, search
                    outputSchema: TrailMCPToolSplitter.outputBranches(outputSchema, [1, 2, 3, 4])
                ),
                .mutating(
                    name: "set_location",
                    title: "Set location",
                    description: "Teleports one device to a point (set; add name, detail and placeId to title and remember the place) or clears (clear) its simulated location. Either ends a running trip. Read it with get_location.",
                    operations: ["set", "clear"],
                    destructive: false,
                    idempotent: true,
                    // mutation
                    outputSchema: TrailMCPToolSplitter.outputBranches(outputSchema, [0])
                ),
                .mutating(
                    name: "save_location_place",
                    title: "Save location place",
                    description: "Saves a place (name, latitude and longitude; detail and placeId optional) in the shared recent places; with an id it updates that place. pinned true or false pins or unpins it; alone with id it changes only the pin. Start a trip with control_location_trip.",
                    operations: ["save_place"],
                    destructive: false,
                    idempotent: false,
                    // places
                    outputSchema: TrailMCPToolSplitter.outputBranches(outputSchema, [2])
                ),
                .mutating(
                    name: "delete_location_place",
                    title: "Delete location place",
                    description: "Deletes a saved place by id from the shared recent places.",
                    operations: ["delete_place"],
                    destructive: true,
                    idempotent: true,
                    // places
                    outputSchema: TrailMCPToolSplitter.outputBranches(outputSchema, [2])
                ),
                .mutating(
                    name: "control_location_trip",
                    title: "Control location trip",
                    description: "Starts a trip to a destination (start: latitude and longitude, placeId, or query text; plus mode car, walk, run or bike), then pause, resume or stop it, or configure it (needs a mode and changes only the speed). Any client may control it; one trip per device. Read it with get_location.",
                    operations: ["start", "pause", "resume", "stop", "configure"],
                    destructive: false,
                    idempotent: false,
                    // trip
                    outputSchema: TrailMCPToolSplitter.outputBranches(outputSchema, [3])
                ),
            ]
            )
        )
    }

    /// Tools with a single operation publish no `operation` argument: the split handler supplies it.
    private static func withoutOperation(
        _ names: Set<String>,
        in definitions: [TrailMCPToolDefinition]
    ) -> [TrailMCPToolDefinition] {
        definitions.map { definition in
            guard names.contains(definition.tool.name),
                case .object(var schema) = definition.tool.inputSchema,
                case .object(var properties)? = schema["properties"]
            else { return definition }
            let handler = definition.handler
            properties["operation"] = nil
            schema["properties"] = .object(properties)
            if case .array(let required)? = schema["required"] {
                schema["required"] = .array(required.filter { $0 != .string("operation") })
            }
            return TrailMCPToolDefinition(
                tool: Tool(
                    name: definition.tool.name,
                    title: definition.tool.title,
                    description: definition.tool.description,
                    inputSchema: .object(schema),
                    annotations: definition.tool.annotations,
                    outputSchema: definition.tool.outputSchema
                ),
                handler: { arguments in
                    if arguments["operation"] != nil {
                        throw TrailMCPArgumentError(message: "Unknown argument: operation.")
                    }
                    return try await handler(arguments)
                }
            )
        }
    }

    static func unsplitDefinitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: toolName,
                    title: "Manage Location",
                    description:
                        "Reads, sets, or clears the simulated location of one Trail device; searches places; lists, saves, pins, and deletes saved places; and drives a trip to a destination (start, pause, resume, stop, configure).",
                    inputSchema: inputSchema,
                    annotations: nil,
                    outputSchema: outputSchema
                ),
                handler: { arguments in
                    let decoded = try decode(arguments)
                    // The places are shared by every device: it never selects one.
                    let deviceID: () throws -> String = {
                        try TrailMCPToolSupport.selectedDevice(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID,
                            client: client
                        )
                    }
                    return try await perform(decoded, deviceID: deviceID, client: client)
                }
            )
        ]
    }

    private static func perform(
        _ decoded: Arguments,
        deviceID: () throws -> String,
        client: any TrailMCPClient
    ) async throws -> CallTool.Result {
        switch decoded.operation {
        case .set:
            let latitude = try required(decoded.latitude, field: "latitude")
            let longitude = try required(decoded.longitude, field: "longitude")
            var place: LocationPlace?
            if let name = decoded.name {
                place = LocationPlace(
                    name: name,
                    detail: decoded.detail,
                    coordinates: try LocationCoordinates(latitude: latitude, longitude: longitude),
                    placeID: decoded.placeID
                )
            } else if decoded.detail != nil || decoded.placeID != nil {
                throw TrailMCPArgumentError(message: "detail and placeId need a name.")
            }
            let result = try await client.setLocation(
                deviceID: try deviceID(),
                latitude: latitude,
                longitude: longitude,
                place: place
            )
            return try TrailMCPResult.success(
                text: place.map { "Location set to \($0.name)." } ?? "Location set.",
                output: result
            )
        case .clear:
            let result = try await client.clearLocation(deviceID: try deviceID())
            return try TrailMCPResult.success(text: "Location cleared.", output: result)
        case .current:
            let result = try await client.currentLocation(deviceID: try deviceID())
            let text =
                switch result.state {
                case let .set(coordinates, _, _):
                    "Location is \(result.place.map { "\($0.name) " } ?? "")"
                        + "(\(coordinates.latitude),\(coordinates.longitude))."
                case .cleared:
                    "Location is not set."
                }
            return try TrailMCPResult.success(text: text, output: result)
        case .search:
            let query = try required(decoded.query, field: "query")
            // The device only ranks the results: without a named one, search still works.
            let result = try await client.searchLocationPlaces(
                query: query,
                deviceID: decoded.deviceID == nil ? nil : try deviceID(),
                limit: decoded.limit
            )
            let text =
                result.places.isEmpty
                ? "No places found for \(query)."
                : "Found \(result.places.count): "
                    + result.places.map(\.name).joined(separator: "; ") + "."
            return try TrailMCPResult.success(text: text, output: result)
        case .places:
            return try places(await client.locationPlaces(), text: "Read the recent places.")
        case .savePlace:
            let id = try identifier(decoded.id)
            if let id, let pinned = decoded.pinned, decoded.name == nil, decoded.latitude == nil,
                decoded.longitude == nil, decoded.detail == nil, decoded.placeID == nil
            {
                let snapshot = try await client.setLocationPlacePinned(id: id, pinned: pinned)
                return try self.places(snapshot, text: pinned ? "Place pinned." : "Place unpinned.")
            }
            let snapshot = try await client.saveLocationPlace(
                id: id,
                name: try required(decoded.name, field: "name"),
                detail: decoded.detail,
                coordinates: try LocationCoordinates(
                    latitude: try required(decoded.latitude, field: "latitude"),
                    longitude: try required(decoded.longitude, field: "longitude")
                ),
                placeID: decoded.placeID,
                pinned: decoded.pinned
            )
            return try self.places(snapshot, text: "Place saved.")
        case .deletePlace:
            let id = try required(try identifier(decoded.id), field: "id")
            return try places(await client.deleteLocationPlace(id: id), text: "Place deleted.")
        case .start:
            let status = try await client.startLocationTrip(
                deviceID: try deviceID(),
                destination: try destination(decoded),
                mode: try required(decoded.mode, field: "mode")
            )
            return try trip(status)
        case .trip:
            return try trip(await client.locationTrip(deviceID: try deviceID()))
        case .pause, .resume, .stop, .configure:
            let action: LocationTripControlAction =
                switch decoded.operation {
                case .pause: .pause
                case .resume: .resume
                case .stop: .stop
                default: .configure
                }
            let status = try await client.controlLocationTrip(
                deviceID: try deviceID(),
                action: action,
                mode: action == .configure ? try required(decoded.mode, field: "mode") : decoded.mode
            )
            return try trip(status)
        }
    }

    /// Exactly one way to name where the trip goes: a point, a resolver id or free text.
    private static func destination(_ decoded: Arguments) throws -> LocationTripDestination {
        let hasPoint = decoded.latitude != nil || decoded.longitude != nil
        let named = [hasPoint, decoded.placeID != nil, decoded.query != nil].filter { $0 }.count
        guard named == 1 else {
            throw TrailMCPArgumentError(
                message: "Give exactly one destination: latitude and longitude, placeId, or query."
            )
        }
        if hasPoint {
            return .coordinates(
                try LocationCoordinates(
                    latitude: try required(decoded.latitude, field: "latitude"),
                    longitude: try required(decoded.longitude, field: "longitude")
                )
            )
        }
        if let placeID = decoded.placeID { return .placeID(placeID) }
        return .query(try required(decoded.query, field: "query"))
    }

    /// Place dates are ISO 8601 strings, as in the CLI, not seconds since 2001.
    private static func places(
        _ library: LocationPlacesSnapshot,
        text: String
    ) throws -> CallTool.Result {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let encoded = try JSONDecoder().decode(Value.self, from: encoder.encode(library))
        return try TrailMCPResult.success(
            text: "\(text) \(library.places.count) places.",
            output: encoded
        )
    }

    private static func trip(_ status: LocationTripStatus) throws -> CallTool.Result {
        try TrailMCPResult.success(text: tripText(status), output: status)
    }

    /// One sentence for the agent: where the trip goes and how far, or why there is none.
    static func tripText(_ status: LocationTripStatus) -> String {
        let target = status.destination?.name ?? "the destination"
        switch status.phase {
        case .routing:
            return "Planning the way to \(target)."
        case .playing, .paused:
            let kilometers = (status.remainingMeters / 100).rounded() / 10
            var text = "On the way to \(target): \(kilometers) km"
            if let seconds = status.remainingSeconds {
                text += ", ETA \(Int((seconds / 60).rounded(.up))) min"
            }
            return text + (status.phase == .paused ? " (paused)." : ".")
        case .completed:
            return "Arrived at \(target)."
        case .failed:
            switch status.failureReason {
            case .noRoute: return "Couldn't find a way there."
            case .placeNotFound: return "Couldn't find that place."
            case .originUnknown: return "The device has no position to start from."
            default: return status.failureDescription ?? "The trip failed."
            }
        case .idle, .stopped:
            return "Trip is \(status.phase.rawValue)."
        }
    }

    private static func identifier(_ value: String?) throws -> UUID? {
        guard let value else { return nil }
        guard let id = UUID(uuidString: value) else {
            throw TrailMCPArgumentError(message: "\(value) is not a place ID.")
        }
        return id
    }
}

extension LocationTool {
    fileprivate enum Operation: String, Decodable, Sendable, CaseIterable {
        case current
        case set
        case clear
        case places
        case search
        case trip
        case savePlace = "save_place"
        case deletePlace = "delete_place"
        case start
        case pause
        case resume
        case stop
        case configure
    }

    fileprivate struct Arguments: Decodable, Sendable {
        let operation: Operation
        let deviceID: String?
        let latitude: Double?
        let longitude: Double?
        let id: String?
        let name: String?
        let detail: String?
        let placeID: String?
        let pinned: Bool?
        let query: String?
        let limit: Int?
        let mode: LocationTravelMode?

        private enum CodingKeys: String, CodingKey {
            case operation, latitude, longitude, id, name, detail, pinned, query, limit
            case mode
            case deviceID = "deviceId"
            case placeID = "placeId"
        }
    }

    fileprivate static func allowedKeys(for operation: Operation) -> Set<String> {
        switch operation {
        case .current, .clear, .trip, .pause, .resume, .stop: ["operation", "deviceId"]
        case .search: ["operation", "deviceId", "query", "limit"]
        case .set: ["operation", "deviceId", "latitude", "longitude", "name", "detail", "placeId"]
        case .places: ["operation"]
        case .savePlace:
            ["operation", "id", "name", "detail", "latitude", "longitude", "placeId", "pinned"]
        case .deletePlace: ["operation", "id"]
        case .start:
            ["operation", "deviceId", "latitude", "longitude", "placeId", "query", "mode"]
        case .configure: ["operation", "deviceId", "mode"]
        }
    }

    fileprivate static func decode(_ arguments: [String: Value]) throws -> Arguments {
        let operation = try operation(in: arguments)
        return try TrailMCPArgumentDecoder.decode(
            Arguments.self,
            from: arguments,
            allowedKeys: allowedKeys(for: operation)
        )
    }

    fileprivate static func operation(in arguments: [String: Value]) throws -> Operation {
        guard case .string(let rawValue) = arguments["operation"],
            let operation = Operation(rawValue: rawValue)
        else {
            let names = Operation.allCases.map(\.rawValue).joined(separator: ", ")
            throw TrailMCPArgumentError(message: "Location operation must be one of: \(names).")
        }
        return operation
    }

    fileprivate static func required<Value>(_ value: Value?, field: String) throws -> Value {
        guard let value else {
            throw TrailMCPArgumentError(message: "Missing required argument: \(field).")
        }
        return value
    }
}

extension LocationTool {
    private static let travelMode = TrailMCPSchema.string(
        description: "How the device travels; walk, run and bike follow walking paths.",
        enum: LocationTravelMode.allCases.map(\.rawValue)
    )

    private static let placeProperties: [String: Value] = [
        "name": TrailMCPSchema.string(),
        "detail": TrailMCPSchema.string(description: "Address line."),
        "placeId": TrailMCPSchema.string(description: "Map resolver id, as search returns it."),
    ]

    private static let identifier = TrailMCPSchema.string(
        description: "Place ID (UUID), as listed by get_location places."
    )

    fileprivate static var inputSchema: Value {
        func branch(
            _ operation: Operation,
            device: Bool = true,
            properties: [String: Value] = [:],
            required: [String] = []
        ) -> Value {
            let base = ["operation": TrailMCPSchema.constantString(operation.rawValue)]
                .merging(properties) { _, replacement in replacement }
            return TrailMCPSchema.object(
                properties: device ? TrailMCPToolSupport.inputProperties(base) : base,
                required: ["operation"] + required
            )
        }
        // Coordinates are plain numbers: TrailClient owns their bounds.
        let coordinates: [String: Value] = [
            "latitude": TrailMCPSchema.number(),
            "longitude": TrailMCPSchema.number(),
        ]
        return TrailMCPSchema.rootOneOf([
            branch(.current),
            branch(
                .search,
                properties: [
                    "query": TrailMCPSchema.string(),
                    "limit": TrailMCPSchema.integer(minimum: 1, maximum: 10),
                ],
                required: ["query"]
            ),
            branch(
                .set,
                properties: coordinates.merging(placeProperties) { _, replacement in replacement },
                required: ["latitude", "longitude"]
            ),
            branch(.clear),
            branch(.places, device: false),
            branch(
                .savePlace,
                device: false,
                properties: coordinates.merging(placeProperties) { _, replacement in replacement }
                    .merging([
                        "id": TrailMCPSchema.string(
                            description: "Place to update (UUID). Omit to add a new place."
                        ),
                        "pinned": TrailMCPSchema.boolean(),
                    ]) { _, replacement in replacement },
                required: []
            ),
            branch(.deletePlace, device: false, properties: ["id": identifier], required: ["id"]),
            branch(
                .start,
                properties: coordinates.merging([
                    "placeId": TrailMCPSchema.string(description: "Map resolver id, as search returns it."),
                    "query": TrailMCPSchema.string(description: "Free text; the first hit near the device wins."),
                    "mode": travelMode,
                ]) { _, replacement in replacement },
                required: ["mode"]
            ),
            branch(.trip),
            branch(.pause),
            branch(.resume),
            branch(.stop),
            branch(.configure, properties: ["mode": travelMode], required: ["mode"]),
        ])
    }

    private static let coordinatesOutput = TrailMCPSchema.object(
        properties: [
            "latitude": TrailMCPSchema.number(),
            "longitude": TrailMCPSchema.number(),
        ],
        required: ["latitude", "longitude"]
    )

    private static let provenance = TrailMCPSchema.string(
        enum: LocationAppliedProvenance.allCases.map(\.rawValue)
    )

    fileprivate static var outputSchema: Value {
        TrailMCPSchema.rootAnyOf([
            mutationOutput, readbackOutput, placesOutput, tripOutput, searchOutput,
        ])
    }

    private static let placeOutput = TrailMCPSchema.object(
        properties: [
            "name": TrailMCPSchema.string(),
            "detail": TrailMCPSchema.string(),
            "coordinates": coordinatesOutput,
            "placeId": TrailMCPSchema.string(),
        ],
        required: ["name", "coordinates"]
    )

    private static let searchOutput = TrailMCPSchema.object(
        properties: [
            "places": TrailMCPSchema.array(items: placeOutput),
            "metadata": TrailMCPCommonSchemas.responseMetadata,
        ],
        required: ["places", "metadata"]
    )

    // LocationMutationResult and LocationReadbackResult have no custom CodingKeys, so their
    // keys keep the uppercase `ID` suffix.
    private static let mutationOutput = TrailMCPSchema.object(
        properties: [
            "deviceID": TrailMCPSchema.string(),
            "sessionID": TrailMCPSchema.string(),
            "generation": TrailMCPSchema.integer(minimum: 0),
            "mutation": TrailMCPSchema.string(enum: ["set", "clear"]),
            "coordinates": coordinatesOutput,
            "metadata": TrailMCPCommonSchemas.responseMetadata,
        ],
        required: ["deviceID", "sessionID", "generation", "mutation", "metadata"]
    )

    // LocationAppliedState is an enum with associated values: one key names the case.
    private static let readbackOutput = TrailMCPSchema.object(
        properties: [
            "deviceID": TrailMCPSchema.string(),
            "sessionID": TrailMCPSchema.string(),
            "generation": TrailMCPSchema.integer(minimum: 0),
            "state": TrailMCPSchema.oneOf([
                TrailMCPSchema.object(
                    properties: [
                        "set": TrailMCPSchema.object(
                            properties: [
                                "coordinates": coordinatesOutput,
                                "provenance": provenance,
                                "revision": TrailMCPSchema.integer(minimum: 0),
                            ],
                            required: ["coordinates", "provenance", "revision"]
                        )
                    ],
                    required: ["set"]
                ),
                TrailMCPSchema.object(
                    properties: [
                        "cleared": TrailMCPSchema.object(
                            properties: [
                                "provenance": provenance,
                                "revision": TrailMCPSchema.integer(minimum: 0),
                            ],
                            required: ["provenance", "revision"]
                        )
                    ],
                    required: ["cleared"]
                ),
            ]),
            "place": placeOutput,
            "metadata": TrailMCPCommonSchemas.responseMetadata,
        ],
        required: ["deviceID", "sessionID", "generation", "state", "metadata"]
    )

    private static let placesOutput = TrailMCPSchema.object(
        properties: [
            "places": TrailMCPSchema.array(
                items: TrailMCPSchema.object(
                    properties: [
                        "id": TrailMCPSchema.string(),
                        "name": TrailMCPSchema.string(),
                        "detail": TrailMCPSchema.string(),
                        "coordinates": coordinatesOutput,
                        "placeId": TrailMCPSchema.string(),
                        "pinned": TrailMCPSchema.boolean(),
                        "lastUsedAt": TrailMCPSchema.string(),
                        "createdAt": TrailMCPSchema.string(),
                        "updatedAt": TrailMCPSchema.string(),
                    ],
                    required: [
                        "id", "name", "coordinates", "pinned", "lastUsedAt", "createdAt",
                        "updatedAt",
                    ]
                )
            ),
            "metadata": TrailMCPCommonSchemas.responseMetadata,
        ],
        required: ["places", "metadata"]
    )

    private static let tripOutput = TrailMCPSchema.object(
        properties: [
            "deviceId": TrailMCPSchema.string(),
            "phase": TrailMCPSchema.string(
                enum: ["idle", "routing", "playing", "paused", "stopped", "completed", "failed"]
            ),
            "currentSegmentIndex": TrailMCPSchema.integer(minimum: 0),
            "currentCoordinates": coordinatesOutput,
            "elapsedMilliseconds": TrailMCPSchema.integer(minimum: 0),
            "distanceMeters": TrailMCPSchema.number(minimum: 0),
            "pathDistanceMeters": TrailMCPSchema.number(minimum: 0),
            "remainingMeters": TrailMCPSchema.number(minimum: 0),
            "remainingSeconds": TrailMCPSchema.number(minimum: 0),
            "fractionCompleted": TrailMCPSchema.number(minimum: 0, maximum: 1),
            "mode": TrailMCPSchema.string(enum: LocationTravelMode.allCases.map(\.rawValue)),
            "effectiveSpeedMetersPerSecond": TrailMCPSchema.number(minimum: 0),
            "destination": placeOutput,
            "pathRevision": TrailMCPSchema.integer(minimum: 0),
            "failureReason": TrailMCPSchema.string(
                enum: LocationTripFailureReason.allCases.map(\.rawValue)
            ),
            "failureDescription": TrailMCPSchema.string(),
            "metadata": TrailMCPCommonSchemas.responseMetadata,
        ],
        required: [
            "deviceId", "phase", "elapsedMilliseconds", "distanceMeters", "pathDistanceMeters",
            "remainingMeters", "fractionCompleted", "metadata",
        ]
    )
}
