import Foundation

/// Selects the source of a finite log backfill.
///
/// Application scope carries exactly one canonical application identifier; device scope carries
/// none. Keeping that shape explicit prevents an ignored application filter from becoming part
/// of an ambiguous request identity.
public enum LogBackfillScope: String, Codable, Hashable, Sendable, CaseIterable {
    case device
    case application
}

/// Stable Trail classification of a source log entry.
///
/// ``LogEntry/sourceLevel`` retains the platform's original spelling when it is available.
public enum LogSeverity: String, Codable, Hashable, Sendable, CaseIterable {
    case critical
    case error
    case warning
    case notice
    case info
    case debug
    case trace
    case unknown
}

/// Where a log entry came from: the platform log, or a React Native app's console and uncaught
/// errors read through its inspector.
public enum LogSource: String, Codable, Hashable, Sendable, CaseIterable {
    case system
    case javascript
}

/// One frame of a JavaScript stack; after Metro symbolicates it, `url` is the source file and
/// `isInternal` marks frames outside the app's own code.
public struct JavaScriptStackFrame: Codable, Hashable, Sendable {
    public let functionName: String?
    public let url: String?
    public let line: Int?
    public let column: Int?
    public let isInternal: Bool

    public init(
        functionName: String? = nil,
        url: String? = nil,
        line: Int? = nil,
        column: Int? = nil,
        isInternal: Bool = false
    ) {
        self.functionName = functionName
        self.url = url
        self.line = line
        self.column = column
        self.isInternal = isInternal
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            functionName: try container.decodeIfPresent(String.self, forKey: .functionName),
            url: try container.decodeIfPresent(String.self, forKey: .url),
            line: try container.decodeIfPresent(Int.self, forKey: .line),
            column: try container.decodeIfPresent(Int.self, forKey: .column),
            isInternal: try container.decodeIfPresent(Bool.self, forKey: .isInternal) ?? false
        )
    }

    private enum CodingKeys: String, CodingKey {
        case functionName, url, line, column
        case isInternal = "internal"
    }
}

/// The console call (`log`, `warn`, …) or uncaught exception behind a JavaScript entry, and its stack.
public struct JavaScriptLogDetail: Codable, Hashable, Sendable {
    public let consoleType: String?
    public let isException: Bool
    public let stack: [JavaScriptStackFrame]

    public init(consoleType: String? = nil, isException: Bool, stack: [JavaScriptStackFrame]) {
        self.consoleType = consoleType
        self.isException = isException
        self.stack = stack
    }
}

/// One structured source log entry returned by a finite backfill.
public struct LogEntry: Codable, Hashable, Sendable {
    public let raw: String
    public let sourceTimestamp: String?
    public let sourceLevel: String?
    public let severity: LogSeverity
    public let message: String
    public let tag: String?
    public let process: String?
    public let subsystem: String?
    public let category: String?
    public let processID: Int?
    public let threadID: Int?
    public let source: LogSource
    public let javascript: JavaScriptLogDetail?

    public init(
        raw: String,
        sourceTimestamp: String? = nil,
        sourceLevel: String? = nil,
        severity: LogSeverity,
        message: String,
        tag: String? = nil,
        process: String? = nil,
        subsystem: String? = nil,
        category: String? = nil,
        processID: Int? = nil,
        threadID: Int? = nil,
        source: LogSource = .system,
        javascript: JavaScriptLogDetail? = nil,
    ) {
        self.source = source
        self.javascript = javascript
        self.raw = raw
        self.sourceTimestamp = sourceTimestamp
        self.sourceLevel = sourceLevel
        self.severity = severity
        self.message = message
        self.tag = tag
        self.process = process
        self.subsystem = subsystem
        self.category = category
        self.processID = processID
        self.threadID = threadID
    }

    private enum CodingKeys: String, CodingKey {
        case raw
        case sourceTimestamp
        case sourceLevel
        case severity
        case message
        case tag
        case process
        case subsystem
        case category
        case processID = "processId"
        case threadID = "threadId"
        case source
        case javascript
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            raw: try container.decode(String.self, forKey: .raw),
            sourceTimestamp: try container.decodeIfPresent(String.self, forKey: .sourceTimestamp),
            sourceLevel: try container.decodeIfPresent(String.self, forKey: .sourceLevel),
            severity: try container.decode(LogSeverity.self, forKey: .severity),
            message: try container.decode(String.self, forKey: .message),
            tag: try container.decodeIfPresent(String.self, forKey: .tag),
            process: try container.decodeIfPresent(String.self, forKey: .process),
            subsystem: try container.decodeIfPresent(String.self, forKey: .subsystem),
            category: try container.decodeIfPresent(String.self, forKey: .category),
            processID: try container.decodeIfPresent(Int.self, forKey: .processID),
            threadID: try container.decodeIfPresent(Int.self, forKey: .threadID),
            source: try container.decodeIfPresent(LogSource.self, forKey: .source) ?? .system,
            javascript: try container.decodeIfPresent(JavaScriptLogDetail.self, forKey: .javascript)
        )
    }
}

/// A bounded, finite log read with the exact request identity that produced it.
public struct LogBackfillResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let scope: LogBackfillScope
    public let applicationID: String?
    public let limit: Int
    public let lookbackSeconds: Int
    /// The source the read was limited to; nil read every source.
    public let source: LogSource?
    public let entries: [LogEntry]
    public let truncated: Bool
    public let droppedLineCount: Int
    public let diagnostics: [SafeDiagnostic]
    /// Where the Trail-held log ring starts (physical iPhone only); nil when the source has no such bound.
    public let coverageStart: Date?
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        scope: LogBackfillScope,
        applicationID: String? = nil,
        limit: Int,
        lookbackSeconds: Int,
        source: LogSource? = nil,
        entries: [LogEntry],
        truncated: Bool,
        droppedLineCount: Int,
        diagnostics: [SafeDiagnostic],
        coverageStart: Date? = nil,
        metadata: ResponseMetadata,
    ) {
        self.source = source
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.scope = scope
        self.applicationID = applicationID
        self.limit = limit
        self.lookbackSeconds = lookbackSeconds
        self.entries = entries
        self.truncated = truncated
        self.droppedLineCount = droppedLineCount
        self.diagnostics = diagnostics
        self.coverageStart = coverageStart
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case sessionID = "sessionId"
        case generation
        case scope
        case applicationID = "applicationId"
        case limit
        case lookbackSeconds
        case source
        case entries
        case truncated
        case droppedLineCount
        case diagnostics
        case coverageStart
        case metadata
    }
}

/// Wire-level limits and request semantics kept private to the Client boundary.
///
/// The values mirror the OpenAPI contract. The Client deliberately owns this copy instead of
/// depending on `TrailTools`, whose domain models must never leak into public transport models.
enum LogBackfillContract {
    static let maximumLimit = 2000
    static let maximumLookbackSeconds = 300

    static let maximumApplicationIDBytes = 255
    static let maximumRawLineBytes = 256 * 1024
    static let maximumAggregateRawBytes = 16 * 1024 * 1024
    static let maximumMessageBytes = 128 * 1024
    static let maximumSourceTimestampBytes = 256
    static let maximumSourceLevelBytes = 64
    static let maximumTagBytes = 4096
    static let maximumProcessBytes = 4096
    static let maximumSubsystemBytes = 4096
    static let maximumCategoryBytes = 4096
    static let maximumDiagnostics = 32

    static func validateRequest(
        scope: LogBackfillScope,
        applicationID: String?,
        limit: Int,
        lookbackSeconds: Int,
    ) throws {
        guard (1 ... maximumLimit).contains(limit) else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Log backfill limit must be within the supported range.",
                details: [
                    .init(key: "field", value: "limit"),
                    .init(key: "minimum", value: "1"),
                    .init(key: "maximum", value: String(maximumLimit)),
                ],
            )
        }

        guard (1 ... maximumLookbackSeconds).contains(lookbackSeconds) else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Log backfill lookback must be within the supported range.",
                details: [
                    .init(key: "field", value: "lookbackSeconds"),
                    .init(key: "minimum", value: "1"),
                    .init(key: "maximum", value: String(maximumLookbackSeconds)),
                ],
            )
        }

        guard isRequestCanonical(scope: scope, applicationID: applicationID) else {
            let message = switch scope {
            case .device:
                "Device-scoped log backfill must not include an application identifier."
            case .application:
                "Application-scoped log backfill requires a canonical bundle identifier."
            }
            throw TrailClientError(
                code: .invalidArgument,
                message: message,
                details: [
                    .init(key: "scope", value: scope.rawValue),
                    .init(key: "field", value: "applicationId"),
                ],
            )
        }
    }

    static func isRequestCanonical(
        scope: LogBackfillScope,
        applicationID: String?,
    ) -> Bool {
        switch scope {
        case .device:
            applicationID == nil
        case .application:
            applicationID.map(isCanonicalBundleID) ?? false
        }
    }

    private static func isCanonicalBundleID(_ value: String) -> Bool {
        guard value.lengthOfBytes(using: .utf8) <= maximumApplicationIDBytes,
              value == value.trimmingCharacters(in: .whitespacesAndNewlines)
        else {
            return false
        }

        return value.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
            isCanonicalBundleLabel($0)
        }
    }

    private static func isCanonicalBundleLabel(_ label: Substring) -> Bool {
        guard !label.isEmpty,
              let first = label.utf8.first,
              let last = label.utf8.last,
              isASCIIAlphaNumeric(first),
              isASCIIAlphaNumeric(last) || last == 0x5F
        else {
            return false
        }

        return label.utf8.allSatisfy { byte in
            isASCIIAlphaNumeric(byte) || byte == 0x2D || byte == 0x5F
        }
    }

    private static func isASCIIAlphaNumeric(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30 ... 0x39, 0x41 ... 0x5A, 0x61 ... 0x7A:
            true
        default:
            false
        }
    }
}

/// The device log archive an explicit export wrote (physical iPhone only).
public struct LogArchiveExport: Codable, Hashable, Sendable {
    /// The `.logarchive` directory on this computer.
    public let path: String
    /// Bytes the device sent.
    public let bytes: Int
    public let durationMilliseconds: Int
    public let metadata: ResponseMetadata

    public init(path: String, bytes: Int, durationMilliseconds: Int, metadata: ResponseMetadata) {
        self.path = path
        self.bytes = bytes
        self.durationMilliseconds = durationMilliseconds
        self.metadata = metadata
    }
}
