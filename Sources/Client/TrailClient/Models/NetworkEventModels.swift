import Foundation

public enum NetworkEventKind: String, Codable, Hashable, Sendable, CaseIterable {
    case request
    case response
    case timing
    case error
}

public enum NetworkFailureStage: String, Codable, Hashable, Sendable, CaseIterable {
    case request
    case response
    case connect
    case tls
    case proxy
    case unknown
}

public enum NetworkFailureKind: String, Codable, Hashable, Sendable, CaseIterable {
    case dns
    case connection
    case tls
    case timeout
    case cancelled
    case proxy
    case unknown
}

public enum NetworkTimingPhaseKind: String, Codable, Hashable, Sendable, CaseIterable {
    case upload
    case wait
    case download
}

public struct NetworkTimingPhase: Codable, Hashable, Sendable {
    public let kind: NetworkTimingPhaseKind
    public let startMilliseconds: Double
    public let durationMilliseconds: Double

    public init(
        kind: NetworkTimingPhaseKind,
        startMilliseconds: Double,
        durationMilliseconds: Double
    ) throws {
        guard startMilliseconds.isFinite, startMilliseconds >= 0,
              durationMilliseconds.isFinite, durationMilliseconds >= 0
        else { throw NetworkEventContract.invalid("timingPhase") }
        self.kind = kind
        self.startMilliseconds = startMilliseconds
        self.durationMilliseconds = durationMilliseconds
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            kind: values.decode(NetworkTimingPhaseKind.self, forKey: .kind),
            startMilliseconds: values.decode(Double.self, forKey: .startMilliseconds),
            durationMilliseconds: values.decode(Double.self, forKey: .durationMilliseconds)
        )
    }
}

public struct NetworkTiming: Codable, Hashable, Sendable {
    public let totalMilliseconds: Double?
    public let phases: [NetworkTimingPhase]

    public init(totalMilliseconds: Double?, phases: [NetworkTimingPhase]) throws {
        guard totalMilliseconds.map({ $0.isFinite && $0 >= 0 }) ?? true,
              phases.count <= 8
        else { throw NetworkEventContract.invalid("timing") }
        self.totalMilliseconds = totalMilliseconds
        self.phases = phases
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            totalMilliseconds: values.decodeIfPresent(Double.self, forKey: .totalMilliseconds),
            phases: values.decode([NetworkTimingPhase].self, forKey: .phases)
        )
    }
}

public struct NetworkBodySummary: Codable, Hashable, Sendable {
    public let byteCount: Int
    public let capturedByteCount: Int
    public let truncated: Bool
    public let contentType: String?
    public let reference: NetworkBodyReference?

    public init(
        byteCount: Int,
        capturedByteCount: Int,
        truncated: Bool,
        contentType: String? = nil,
        reference: NetworkBodyReference? = nil
    ) throws {
        guard byteCount >= 0,
              capturedByteCount >= 0,
              capturedByteCount <= byteCount,
              truncated == (capturedByteCount < byteCount),
              contentType?.utf8.count ?? 0 <= 1_024,
              reference.map({
                  $0.byteCount == byteCount
                      && $0.capturedCount == capturedByteCount
                      && $0.truncated == truncated
              }) ?? true
        else { throw NetworkEventContract.invalid("body") }
        self.byteCount = byteCount
        self.capturedByteCount = capturedByteCount
        self.truncated = truncated
        self.contentType = contentType
        self.reference = reference
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            byteCount: values.decode(Int.self, forKey: .byteCount),
            capturedByteCount: values.decode(Int.self, forKey: .capturedByteCount),
            truncated: values.decode(Bool.self, forKey: .truncated),
            contentType: values.decodeIfPresent(String.self, forKey: .contentType),
            reference: values.decodeIfPresent(NetworkBodyReference.self, forKey: .reference)
        )
    }
}

/// One immutable, bounded traffic observation delivered by Network live events.
public struct NetworkEvent: Codable, Hashable, Sendable {
    public let kind: NetworkEventKind
    public let flowID: String
    public let observedAt: String
    public let monotonicNanoseconds: UInt64?
    public let method: String?
    public let url: String?
    public let status: Int?
    public let statusText: String?
    public let headers: [String: [String]]?
    public let body: NetworkBodySummary?
    public let timing: NetworkTiming?
    public let failureStage: NetworkFailureStage?
    public let failureKind: NetworkFailureKind?
    public let errorCode: String?
    public let errorMessage: String?

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            kind: values.decode(NetworkEventKind.self, forKey: .kind),
            flowID: values.decode(String.self, forKey: .flowID),
            observedAt: values.decode(String.self, forKey: .observedAt),
            monotonicNanoseconds: values.decodeIfPresent(UInt64.self, forKey: .monotonicNanoseconds),
            method: values.decodeIfPresent(String.self, forKey: .method),
            url: values.decodeIfPresent(String.self, forKey: .url),
            status: values.decodeIfPresent(Int.self, forKey: .status),
            statusText: values.decodeIfPresent(String.self, forKey: .statusText),
            headers: values.decodeIfPresent([String: [String]].self, forKey: .headers),
            body: values.decodeIfPresent(NetworkBodySummary.self, forKey: .body),
            timing: values.decodeIfPresent(NetworkTiming.self, forKey: .timing),
            failureStage: values.decodeIfPresent(NetworkFailureStage.self, forKey: .failureStage),
            failureKind: values.decodeIfPresent(NetworkFailureKind.self, forKey: .failureKind),
            errorCode: values.decodeIfPresent(String.self, forKey: .errorCode),
            errorMessage: values.decodeIfPresent(String.self, forKey: .errorMessage)
        )
    }

    public static func request(
        flowID: String,
        observedAt: String,
        monotonicNanoseconds: UInt64? = nil,
        method: String,
        url: String,
        headers: [String: [String]],
        body: NetworkBodySummary? = nil
    ) throws -> Self {
        try Self(
            kind: .request,
            flowID: flowID,
            observedAt: observedAt,
            monotonicNanoseconds: monotonicNanoseconds,
            method: method,
            url: url,
            headers: headers,
            body: body
        )
    }

    public static func response(
        flowID: String,
        observedAt: String,
        monotonicNanoseconds: UInt64? = nil,
        status: Int,
        statusText: String? = nil,
        headers: [String: [String]],
        body: NetworkBodySummary? = nil
    ) throws -> Self {
        try Self(
            kind: .response,
            flowID: flowID,
            observedAt: observedAt,
            monotonicNanoseconds: monotonicNanoseconds,
            status: status,
            statusText: statusText,
            headers: headers,
            body: body
        )
    }

    public static func timing(
        flowID: String,
        observedAt: String,
        monotonicNanoseconds: UInt64? = nil,
        timing: NetworkTiming
    ) throws -> Self {
        try Self(
            kind: .timing,
            flowID: flowID,
            observedAt: observedAt,
            monotonicNanoseconds: monotonicNanoseconds,
            timing: timing
        )
    }

    public static func failure(
        flowID: String,
        observedAt: String,
        monotonicNanoseconds: UInt64? = nil,
        stage: NetworkFailureStage,
        failureKind: NetworkFailureKind? = nil,
        code: String? = nil,
        message: String
    ) throws -> Self {
        try Self(
            kind: .error,
            flowID: flowID,
            observedAt: observedAt,
            monotonicNanoseconds: monotonicNanoseconds,
            failureStage: stage,
            failureKind: failureKind,
            errorCode: code,
            errorMessage: message
        )
    }

    private init(
        kind: NetworkEventKind,
        flowID: String,
        observedAt: String,
        monotonicNanoseconds: UInt64? = nil,
        method: String? = nil,
        url: String? = nil,
        status: Int? = nil,
        statusText: String? = nil,
        headers: [String: [String]]? = nil,
        body: NetworkBodySummary? = nil,
        timing: NetworkTiming? = nil,
        failureStage: NetworkFailureStage? = nil,
        failureKind: NetworkFailureKind? = nil,
        errorCode: String? = nil,
        errorMessage: String? = nil
    ) throws {
        guard NetworkEventContract.token(flowID, maximumBytes: 255),
              NetworkEventContract.token(observedAt, maximumBytes: 128),
              NetworkEventContract.validHeaders(headers)
        else { throw NetworkEventContract.invalid("eventIdentity") }

        let validShape = switch kind {
        case .request:
            method.map { NetworkEventContract.token($0, maximumBytes: 64) } == true
                && url.map { NetworkEventContract.token($0, maximumBytes: 16 * 1_024) } == true
                && headers != nil && status == nil && statusText == nil && timing == nil
                && failureStage == nil && failureKind == nil && errorCode == nil
                && errorMessage == nil
        case .response:
            status.map { (100 ... 999).contains($0) } == true
                && headers != nil && method == nil && url == nil && timing == nil
                && failureStage == nil && failureKind == nil && errorCode == nil
                && errorMessage == nil
                && (statusText.map { NetworkEventContract.token($0, maximumBytes: 1_024) } ?? true)
        case .timing:
            timing != nil && method == nil && url == nil && status == nil && headers == nil
                && body == nil && statusText == nil && failureStage == nil
                && failureKind == nil && errorCode == nil && errorMessage == nil
        case .error:
            failureStage != nil
                && errorMessage.map { NetworkEventContract.token($0, maximumBytes: 4_096) } == true
                && method == nil && url == nil && status == nil && headers == nil
                && body == nil && timing == nil && statusText == nil
                && (errorCode.map { NetworkEventContract.token($0, maximumBytes: 1_024) } ?? true)
        }
        guard validShape else { throw NetworkEventContract.invalid("eventPayload") }
        self.kind = kind
        self.flowID = flowID
        self.observedAt = observedAt
        self.monotonicNanoseconds = monotonicNanoseconds
        self.method = method
        self.url = url
        self.status = status
        self.statusText = statusText
        self.headers = headers.map(NetworkEventContract.normalizedHeaders)
        self.body = body
        self.timing = timing
        self.failureStage = failureStage
        self.failureKind = failureKind
        self.errorCode = errorCode
        self.errorMessage = errorMessage
    }

    private enum CodingKeys: String, CodingKey {
        case kind, observedAt, monotonicNanoseconds, method, url, status, statusText
        case headers, body, timing, failureStage, failureKind, errorCode, errorMessage
        case flowID = "flowId"
    }
}

public struct NetworkEventStreamOpened: Codable, Hashable, Sendable {
    public let streamID: String
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let trafficID: String

    public init(
        streamID: String,
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        trafficID: String
    ) {
        self.streamID = streamID
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.trafficID = trafficID
    }

    private enum CodingKeys: String, CodingKey {
        case streamID = "streamId"
        case deviceID = "deviceId"
        case sessionID = "sessionId"
        case generation
        case trafficID = "trafficId"
    }
}

public enum NetworkEventStreamCloseReason: String, Codable, Hashable, Sendable, CaseIterable {
    case clientRequest
    case disconnected
    case cancelled
    case trafficStopped
    case daemonShutdown
    case invalidated
}

public enum NetworkEventStreamEvent: Hashable, Sendable {
    case event(sequence: UInt64, networkEvent: NetworkEvent)
    case dropped(sequence: UInt64, count: UInt64)
    case closed(sequence: UInt64, reason: NetworkEventStreamCloseReason)
}

private enum NetworkEventContract {
    static func token(_ value: String, maximumBytes: Int) -> Bool {
        !value.isEmpty && value.utf8.count <= maximumBytes
            && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func validHeaders(_ headers: [String: [String]]?) -> Bool {
        guard let headers else { return true }
        return headers.count <= 256 && headers.allSatisfy { name, values in
            token(name, maximumBytes: 256) && values.count <= 64
                && values.allSatisfy { $0.utf8.count <= 16 * 1_024 }
        }
    }

    static func normalizedHeaders(_ headers: [String: [String]]) -> [String: [String]] {
        var normalized: [String: [String]] = [:]
        for (name, values) in headers {
            normalized[name.lowercased(), default: []].append(contentsOf: values)
        }
        return normalized
    }

    static func invalid(_ field: String) -> TrailClientError {
        TrailClientError(
            code: .protocolMismatch,
            message: "The daemon sent an invalid Network event.",
            details: [.init(key: "field", value: field)]
        )
    }
}
