import Foundation
import TrailRuntime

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
        else {
            throw TrailError(code: .invalidArgument, message: "Network timing is invalid.")
        }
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

    private enum CodingKeys: String, CodingKey {
        case kind, startMilliseconds, durationMilliseconds
    }
}

public struct NetworkTiming: Codable, Hashable, Sendable {
    public let totalMilliseconds: Double?
    public let phases: [NetworkTimingPhase]

    public init(totalMilliseconds: Double?, phases: [NetworkTimingPhase]) throws {
        guard totalMilliseconds.map({ $0.isFinite && $0 >= 0 }) ?? true,
              phases.count <= 8
        else {
            throw TrailError(code: .invalidArgument, message: "Network timing is invalid.")
        }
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

    private enum CodingKeys: String, CodingKey {
        case totalMilliseconds, phases
    }
}

public struct NetworkBodyReference: Codable, Hashable, Sendable {
    public let sha256: String
    public let byteCount: Int
    public let capturedCount: Int
    public let mediaType: String?
    public let charset: String?
    public let contentEncoding: String?
    public let filename: String?
    public let truncated: Bool

    public init(
        sha256: String,
        byteCount: Int,
        capturedCount: Int,
        mediaType: String? = nil,
        charset: String? = nil,
        contentEncoding: String? = nil,
        filename: String? = nil,
        truncated: Bool
    ) throws {
        guard Self.isSHA256(sha256),
              byteCount >= 0,
              capturedCount >= 0,
              capturedCount <= byteCount,
              truncated == (capturedCount < byteCount),
              Self.isBounded(mediaType, maximumBytes: 1_024),
              Self.isBounded(charset, maximumBytes: 256),
              Self.isBounded(contentEncoding, maximumBytes: 256),
              Self.isBounded(filename, maximumBytes: 4_096)
        else {
            throw TrailError(code: .invalidArgument, message: "Network body reference is invalid.")
        }
        self.sha256 = sha256
        self.byteCount = byteCount
        self.capturedCount = capturedCount
        self.mediaType = mediaType
        self.charset = charset
        self.contentEncoding = contentEncoding
        self.filename = filename
        self.truncated = truncated
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            sha256: values.decode(String.self, forKey: .sha256),
            byteCount: values.decode(Int.self, forKey: .byteCount),
            capturedCount: values.decode(Int.self, forKey: .capturedCount),
            mediaType: values.decodeIfPresent(String.self, forKey: .mediaType),
            charset: values.decodeIfPresent(String.self, forKey: .charset),
            contentEncoding: values.decodeIfPresent(String.self, forKey: .contentEncoding),
            filename: values.decodeIfPresent(String.self, forKey: .filename),
            truncated: values.decode(Bool.self, forKey: .truncated)
        )
    }

    private enum CodingKeys: String, CodingKey {
        case sha256, byteCount, capturedCount, mediaType, charset, contentEncoding, filename
        case truncated
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { byte in
            (48 ... 57).contains(byte) || (97 ... 102).contains(byte)
        }
    }

    private static func isBounded(_ value: String?, maximumBytes: Int) -> Bool {
        guard let value else { return true }
        return !value.isEmpty
            && value.utf8.count <= maximumBytes
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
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
        guard byteCount >= 0, capturedByteCount >= 0, capturedByteCount <= byteCount,
              truncated == (capturedByteCount < byteCount),
              Self.isValidContentType(contentType),
              reference.map({ reference in
                  reference.byteCount == byteCount
                      && reference.capturedCount == capturedByteCount
                      && reference.truncated == truncated
              }) ?? true
        else {
            throw TrailError(code: .invalidArgument, message: "Network body summary is invalid.")
        }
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

    private enum CodingKeys: String, CodingKey {
        case byteCount, capturedByteCount, truncated, contentType, reference
    }

    private static func isValidContentType(_ value: String?) -> Bool {
        guard let value else { return true }
        return !value.isEmpty
            && value.utf8.count <= 1_024
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
}

/// One immutable traffic observation. Payload groups are optional on the wire but the
/// initializer enforces exactly the group selected by `kind`.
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

    private enum CodingKeys: String, CodingKey {
        case kind, observedAt, monotonicNanoseconds, method, url, status, statusText
        case headers, body, timing, failureStage, failureKind, errorCode, errorMessage
        case flowID = "flowId"
    }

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
        guard Self.isToken(flowID, maximumBytes: 255),
              Self.isToken(observedAt, maximumBytes: 128),
              Self.validHeaders(headers)
        else {
            throw TrailError(code: .invalidArgument, message: "Network event identity is invalid.")
        }
        let shapeIsValid = switch kind {
        case .request:
            method.map({ Self.isToken($0, maximumBytes: 64) }) == true
                && url.map({ Self.isToken($0, maximumBytes: 16 * 1_024) }) == true
                && headers != nil && status == nil && statusText == nil && timing == nil
                && failureStage == nil && failureKind == nil && errorCode == nil
                && errorMessage == nil
        case .response:
            status.map({ (100 ... 999).contains($0) }) == true
                && headers != nil && method == nil && url == nil && timing == nil
                && failureStage == nil && failureKind == nil && errorCode == nil
                && errorMessage == nil
                && (statusText.map({ Self.isToken($0, maximumBytes: 1_024) }) ?? true)
        case .timing:
            timing != nil && method == nil && url == nil && status == nil && headers == nil
                && body == nil && statusText == nil && failureStage == nil
                && failureKind == nil && errorCode == nil && errorMessage == nil
        case .error:
            failureStage != nil && errorMessage.map({ Self.isToken($0, maximumBytes: 4_096) }) == true
                && method == nil && url == nil && status == nil && headers == nil
                && body == nil && timing == nil && statusText == nil
                && (errorCode.map({ Self.isToken($0, maximumBytes: 1_024) }) ?? true)
        }
        guard shapeIsValid else {
            throw TrailError(code: .invalidArgument, message: "Network event payload is invalid.")
        }
        self.kind = kind
        self.flowID = flowID
        self.observedAt = observedAt
        self.monotonicNanoseconds = monotonicNanoseconds
        self.method = method
        self.url = url
        self.status = status
        self.statusText = statusText
        self.headers = headers.map(Self.normalizedHeaders)
        self.body = body
        self.timing = timing
        self.failureStage = failureStage
        self.failureKind = failureKind
        self.errorCode = errorCode
        self.errorMessage = errorMessage
    }

    private static func isToken(_ value: String, maximumBytes: Int) -> Bool {
        !value.isEmpty && value.utf8.count <= maximumBytes
            && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func validHeaders(_ headers: [String: [String]]?) -> Bool {
        guard let headers else { return true }
        return headers.count <= 256 && headers.allSatisfy { name, values in
            isToken(name, maximumBytes: 256) && values.count <= 64
                && values.allSatisfy { $0.utf8.count <= 16 * 1_024 }
        }
    }

    private static func normalizedHeaders(_ headers: [String: [String]]) -> [String: [String]] {
        var normalized: [String: [String]] = [:]
        for (name, values) in headers {
            normalized[name.lowercased(), default: []].append(contentsOf: values)
        }
        return normalized
    }
}
