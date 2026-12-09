import Foundation
import TrailRuntime

/// The log source to query within one device Session.
///
/// An application-scoped request has a single, canonical bundle identifier. A device-scoped
/// request deliberately has none: accepting an ignored application identifier would make the
/// request identity ambiguous across the daemon, client, and CLI boundaries.
public enum LogBackfillScope: String, Codable, Hashable, Sendable, CaseIterable {
    case device
    case application
}

/// The normalized severity Trail assigns to a source log entry.
///
/// `sourceLevel` on ``LogEntry`` remains the unmodified platform spelling. This enum is the
/// stable product-level classification used for filtering and presentation.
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

/// Bounds shared by log backfill requests and native provider payload validation.
///
/// These are intentionally byte limits rather than `String.count` limits because every exposed
/// value ultimately crosses a JSON/NDJSON boundary.
public enum LogBackfillLimits {
    public static let defaultLimit = 200
    public static let maximumLimit = 2000
    public static let defaultLookbackSeconds = 30
    public static let maximumLookbackSeconds = 300

    public static let maximumApplicationIDBytes = 255
    public static let maximumRawLineBytes = 256 * 1024
    public static let maximumAggregateRawBytes = 16 * 1024 * 1024
    public static let maximumMessageBytes = 128 * 1024
    public static let maximumSourceTimestampBytes = 256
    public static let maximumSourceLevelBytes = 64
    public static let maximumTagBytes = 4096
    public static let maximumProcessBytes = 4096
    public static let maximumSubsystemBytes = 4096
    public static let maximumCategoryBytes = 4096
    public static let maximumDiagnostics = 32
}

/// A finite request for recent, structured device logs.
///
/// The request is value-identifiable and travels unchanged into ``LogBackfillResult`` so callers
/// can always associate a response with its scope, application filter, and bounds.
public struct LogBackfillRequest: Codable, Hashable, Sendable {
    public let scope: LogBackfillScope
    public let applicationID: String?
    public let limit: Int
    public let lookbackSeconds: Int
    /// Only entries from this source; nil reads every source the app has.
    public let source: LogSource?

    public init(
        scope: LogBackfillScope,
        applicationID: String? = nil,
        limit: Int = LogBackfillLimits.defaultLimit,
        lookbackSeconds: Int = LogBackfillLimits.defaultLookbackSeconds,
        source: LogSource? = nil,
    ) throws {
        // JavaScript belongs to one React Native app; a device-wide read has no app to inspect.
        if source == .javascript, scope != .application {
            throw TrailError(
                code: .invalidArgument,
                message: "JavaScript logs are read for one application.",
                details: [
                    .init(key: "field", value: "source"),
                    .init(key: "scope", value: scope.rawValue),
                ],
            )
        }
        guard (1 ... LogBackfillLimits.maximumLimit).contains(limit) else {
            throw TrailError(
                code: .invalidArgument,
                message: "Log backfill limit must be within the supported range.",
                details: [
                    .init(key: "field", value: "limit"),
                    .init(key: "minimum", value: "1"),
                    .init(key: "maximum", value: String(LogBackfillLimits.maximumLimit)),
                ],
            )
        }

        guard (1 ... LogBackfillLimits.maximumLookbackSeconds).contains(lookbackSeconds) else {
            throw TrailError(
                code: .invalidArgument,
                message: "Log backfill lookback must be within the supported range.",
                details: [
                    .init(key: "field", value: "lookbackSeconds"),
                    .init(key: "minimum", value: "1"),
                    .init(key: "maximum", value: String(LogBackfillLimits.maximumLookbackSeconds)),
                ],
            )
        }

        switch scope {
        case .device:
            guard applicationID == nil else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Device-scoped log backfill must not include an application identifier.",
                    details: [
                        .init(key: "scope", value: scope.rawValue),
                        .init(key: "field", value: "applicationId"),
                    ],
                )
            }
        case .application:
            guard let applicationID, Self.isCanonicalBundleID(applicationID) else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Application-scoped log backfill requires a canonical bundle identifier.",
                    details: [
                        .init(key: "scope", value: scope.rawValue),
                        .init(key: "field", value: "applicationId"),
                    ],
                )
            }
        }

        self.scope = scope
        self.applicationID = applicationID
        self.limit = limit
        self.lookbackSeconds = lookbackSeconds
        self.source = source
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            scope: container.decode(LogBackfillScope.self, forKey: .scope),
            applicationID: container.decodeIfPresent(String.self, forKey: .applicationID),
            limit: container.decodeIfPresent(Int.self, forKey: .limit)
                ?? LogBackfillLimits.defaultLimit,
            lookbackSeconds: container.decodeIfPresent(Int.self, forKey: .lookbackSeconds)
                ?? LogBackfillLimits.defaultLookbackSeconds,
            source: container.decodeIfPresent(LogSource.self, forKey: .source),
        )
    }

    private enum CodingKeys: String, CodingKey {
        case scope
        case applicationID = "applicationId"
        case limit
        case lookbackSeconds
        case source
    }

    /// A canonical bundle ID is an exact, non-empty sequence of ASCII labels.
    ///
    /// Case is deliberately preserved: real iOS bundle IDs such as `com.example.SampleApp`
    /// are valid identities. Canonicality here rejects normalizable variants (whitespace,
    /// separators, empty labels, wildcards) without rewriting a caller's identifier.
    private static func isCanonicalBundleID(_ value: String) -> Bool {
        guard value.lengthOfBytes(using: .utf8) <= LogBackfillLimits.maximumApplicationIDBytes,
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

/// Where a log entry came from. `system` is the platform log (os_log/logcat); `javascript` is a
/// React Native app's console and uncaught errors, read through its inspector.
public enum LogSource: String, Codable, Hashable, Sendable, CaseIterable {
    case system
    case javascript
}

/// One frame of a JavaScript stack. After Metro symbolicates it, `url` is the source file and
/// `isInternal` marks frames outside the app's code (React, polyfills, `node_modules`), so a
/// reader can point at the first frame that is the app's.
public struct JavaScriptStackFrame: Codable, Hashable, Sendable {
    public let functionName: String?
    public let url: String?
    public let line: Int?
    public let column: Int?
    public let isInternal: Bool

    public init(functionName: String?, url: String?, line: Int?, column: Int?, isInternal: Bool = false) {
        self.functionName = functionName.flatMap { $0.isEmpty ? nil : String($0.prefix(1_024)) }
        self.url = url.flatMap { $0.isEmpty ? nil : String($0.prefix(4_096)) }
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

/// What only a JavaScript entry carries: the console call (`log`, `warn`, …) or that it was an
/// uncaught exception, and the stack (outermost call last, at most 32 frames).
public struct JavaScriptLogDetail: Codable, Hashable, Sendable {
    public static let maximumFrames = 32

    public let consoleType: String?
    public let isException: Bool
    public let stack: [JavaScriptStackFrame]

    public init(consoleType: String?, isException: Bool, stack: [JavaScriptStackFrame]) {
        self.consoleType = consoleType.map { String($0.prefix(64)) }
        self.isException = isException
        self.stack = Array(stack.prefix(Self.maximumFrames))
    }

    /// The first frame in the app's own code, else the first frame.
    public var origin: JavaScriptStackFrame? {
        stack.first { !$0.isInternal } ?? stack.first
    }
}

/// One normalized log entry while preserving the original source representation.
///
/// `raw` is never parsed or regenerated by the domain layer. Native providers keep it exactly as
/// emitted so a caller can inspect or copy the original platform record.
public struct LogEntry: Codable, Hashable, Sendable {
    public let raw: String
    public let severity: LogSeverity
    public let sourceTimestamp: String?
    public let sourceLevel: String?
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
        severity: LogSeverity,
        sourceTimestamp: String? = nil,
        sourceLevel: String? = nil,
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
        self.raw = raw
        self.severity = severity
        self.sourceTimestamp = sourceTimestamp
        self.sourceLevel = sourceLevel
        self.message = message
        self.tag = tag
        self.process = process
        self.subsystem = subsystem
        self.category = category
        self.processID = processID
        self.threadID = threadID
        self.source = source
        self.javascript = javascript
    }

    /// The same entry with another JavaScript detail (e.g. its stack symbolicated).
    public func replacingJavaScript(_ detail: JavaScriptLogDetail?) -> LogEntry {
        LogEntry(
            raw: raw, severity: severity, sourceTimestamp: sourceTimestamp, sourceLevel: sourceLevel,
            message: message, tag: tag, process: process, subsystem: subsystem, category: category,
            processID: processID, threadID: threadID, source: source, javascript: detail
        )
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            raw: try container.decode(String.self, forKey: .raw),
            severity: try container.decode(LogSeverity.self, forKey: .severity),
            sourceTimestamp: try container.decodeIfPresent(String.self, forKey: .sourceTimestamp),
            sourceLevel: try container.decodeIfPresent(String.self, forKey: .sourceLevel),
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

    private enum CodingKeys: String, CodingKey {
        case source
        case javascript
        case raw
        case severity
        case sourceTimestamp
        case sourceLevel
        case message
        case tag
        case process
        case subsystem
        case category
        case processID = "processId"
        case threadID = "threadId"
    }
}

/// Native provider output before Trail binds it to a particular Session generation.
///
/// Providers must preserve the original entry order. ``TrailToolbox/readLogBackfill(_:using:)``
/// validates that bounded payload and adds provenance after the provider completes.
public struct LogBackfillProviderPayload: Codable, Hashable, Sendable {
    public let entries: [LogEntry]
    public let truncated: Bool
    public let droppedLineCount: Int
    public let diagnostics: [SafeDiagnostic]
    /// Where the Trail-held log ring starts (physical iPhone only); nil when the source has no such bound.
    public let coverageStart: Date?

    public init(
        entries: [LogEntry],
        truncated: Bool = false,
        droppedLineCount: Int = 0,
        diagnostics: [SafeDiagnostic] = [],
        coverageStart: Date? = nil,
    ) {
        self.entries = entries
        self.truncated = truncated
        self.droppedLineCount = droppedLineCount
        self.diagnostics = diagnostics
        self.coverageStart = coverageStart
    }
}

/// A validated finite log backfill bound to the Session that produced it.
public struct LogBackfillResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let request: LogBackfillRequest
    public let entries: [LogEntry]
    public let truncated: Bool
    public let droppedLineCount: Int
    public let diagnostics: [SafeDiagnostic]
    /// Where the Trail-held log ring starts (physical iPhone only); nil when the source has no such bound.
    public let coverageStart: Date?

    public init(
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        request: LogBackfillRequest,
        entries: [LogEntry],
        truncated: Bool,
        droppedLineCount: Int,
        diagnostics: [SafeDiagnostic],
        coverageStart: Date? = nil,
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.request = request
        self.entries = entries
        self.truncated = truncated
        self.droppedLineCount = droppedLineCount
        self.diagnostics = diagnostics
        self.coverageStart = coverageStart
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case sessionID = "sessionId"
        case generation
        case request
        case entries
        case truncated
        case droppedLineCount
        case diagnostics
        case coverageStart
    }
}
