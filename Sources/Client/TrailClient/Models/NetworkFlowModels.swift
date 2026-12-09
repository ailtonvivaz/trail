public enum NetworkFlowQueryOperation: String, Codable, Hashable, Sendable, CaseIterable {
    case list
    case detail
    case schema
}

/// Narrows a flow list on the daemon before the recency `limit` keeps the newest matches, so
/// telemetry can no longer push the call you want out of the window. All given criteria must
/// match. Only meaningful for `list`.
public struct NetworkFlowQueryFilter: Codable, Hashable, Sendable {
    /// Case-insensitive substring of the URL host.
    public let host: String?
    /// Case-insensitive exact HTTP method.
    public let method: String?
    /// An exact status code (`404`) or a class (`4xx`); a flow with no response never matches.
    public let status: String?
    /// Case-sensitive substring of the URL path.
    public let route: String?

    public static let none = NetworkFlowQueryFilter()

    public var isEmpty: Bool { self == .none }

    public init(host: String? = nil, method: String? = nil, status: String? = nil, route: String? = nil) {
        self.host = host
        self.method = method
        self.status = status
        self.route = route
    }

    /// Rejects what the daemon would reject, before the round trip.
    public func validate() throws {
        for (field, value) in [("host", host), ("method", method), ("route", route)] where value?.isEmpty == true {
            throw TrailClientError(
                code: .invalidArgument,
                message: "The Network \(field) filter must not be empty.",
                details: [.init(key: "field", value: field)]
            )
        }
        if let status {
            let lowered = status.lowercased()
            let isClass = lowered.count == 3 && lowered.hasSuffix("xx")
                && lowered.first.flatMap(\.wholeNumberValue).map { (1 ... 5).contains($0) } == true
            let isCode = Int(status).map { (100 ... 599).contains($0) && status.count == 3 } == true
            guard isClass || isCode else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "The Network status filter must be a code such as 404 or a class such as 4xx.",
                    details: [.init(key: "field", value: "status")]
                )
            }
        }
    }
}

public struct NetworkFlowSummary: Codable, Hashable, Sendable {
    public let flowID: String
    public let observedAt: String
    public let method: String?
    public let url: String?
    public let status: Int?
    public let eventKinds: [NetworkEventKind]

    public init(
        flowID: String,
        observedAt: String,
        method: String?,
        url: String?,
        status: Int?,
        eventKinds: [NetworkEventKind]
    ) {
        self.flowID = flowID
        self.observedAt = observedAt
        self.method = method
        self.url = url
        self.status = status
        self.eventKinds = eventKinds
    }

    private enum CodingKeys: String, CodingKey {
        case flowID = "flowId"
        case observedAt, method, url, status, eventKinds
    }
}

public struct NetworkFlowEventDetail: Codable, Hashable, Sendable {
    public let kind: NetworkEventKind
    public let observedAt: String
    public let monotonicNanoseconds: UInt64?
    public let method: String?
    public let url: String?
    public let status: Int?
    public let statusText: String?
    public let body: NetworkBodySummary?
    public let timing: NetworkTiming?
    public let failureStage: NetworkFailureStage?
    public let failureKind: NetworkFailureKind?
    public let errorCode: String?
    public let errorMessage: String?

    public init(
        kind: NetworkEventKind,
        observedAt: String,
        monotonicNanoseconds: UInt64?,
        method: String?,
        url: String?,
        status: Int?,
        statusText: String?,
        body: NetworkBodySummary?,
        timing: NetworkTiming?,
        failureStage: NetworkFailureStage?,
        failureKind: NetworkFailureKind?,
        errorCode: String?,
        errorMessage: String?
    ) {
        self.kind = kind
        self.observedAt = observedAt
        self.monotonicNanoseconds = monotonicNanoseconds
        self.method = method
        self.url = url
        self.status = status
        self.statusText = statusText
        self.body = body
        self.timing = timing
        self.failureStage = failureStage
        self.failureKind = failureKind
        self.errorCode = errorCode
        self.errorMessage = errorMessage
    }
}

public enum NetworkBodyDirection: String, Codable, Hashable, Sendable, CaseIterable {
    case request
    case response
}

public struct NetworkBodySchemaSummary: Codable, Hashable, Sendable {
    public let direction: NetworkBodyDirection
    public let contentType: String?
    public let schemaAvailable: Bool
    public let reason: String

    public init(direction: NetworkBodyDirection, contentType: String?) {
        self.direction = direction
        self.contentType = contentType
        schemaAvailable = false
        reason = "body_not_retained"
    }
}

public struct NetworkFlowQueryResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let trafficID: String
    public let operation: NetworkFlowQueryOperation
    public let active: Bool
    public let droppedEventCount: Int
    public let flows: [NetworkFlowSummary]
    public let events: [NetworkFlowEventDetail]
    public let schemas: [NetworkBodySchemaSummary]
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        trafficID: String,
        operation: NetworkFlowQueryOperation,
        active: Bool,
        droppedEventCount: Int,
        flows: [NetworkFlowSummary],
        events: [NetworkFlowEventDetail],
        schemas: [NetworkBodySchemaSummary],
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.trafficID = trafficID
        self.operation = operation
        self.active = active
        self.droppedEventCount = droppedEventCount
        self.flows = flows
        self.events = events
        self.schemas = schemas
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case trafficID = "trafficId"
        case operation, active, droppedEventCount, flows, events, schemas, metadata
    }
}
