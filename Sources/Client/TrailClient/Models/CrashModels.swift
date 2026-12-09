import Foundation

// Crash collection. Every value is
// what the daemon read from the evidence, never guessed; raw values match the wire contract.

/// How the process ended, read from an explicit field of its evidence.
public enum CrashKind: String, Codable, Hashable, Sendable, CaseIterable {
    case signal
    case objcException = "objc_exception"
    case swiftFatal = "swift_fatal"
    case javaException = "java_exception"
    case nativeSignal = "native_signal"
    case anr
    case jsFatal = "js_fatal"
    case unknown
}

public enum CrashCompleteness: String, Codable, Hashable, Sendable, CaseIterable {
    /// Known from the death itself; the system report is not in yet.
    case provisional
    /// The system report is attached.
    case complete
}

public enum CrashPendingReason: String, Codable, Hashable, Sendable, CaseIterable {
    case awaitingSystemReport = "awaiting_system_report"
    case systemReportNotFound = "system_report_not_found"
}

public enum CrashProcessRole: String, Codable, Hashable, Sendable, CaseIterable {
    case application
    case system
}

public enum CrashDiscovery: String, Codable, Hashable, Sendable, CaseIterable {
    /// Trail saw the process die.
    case live
    /// Found in the system's reports, from a time Trail was not watching.
    case history
}

public enum CrashSourceKind: String, Codable, Hashable, Sendable, CaseIterable {
    case processExit = "process_exit"
    case processLog = "process_log"
    case systemReport = "system_report"
    case crashBuffer = "crash_buffer"
    case dropbox
    case tombstone
}

public enum CrashDetail: String, Codable, Hashable, Sendable, CaseIterable {
    case summary
    case full
}

/// The platform's own words for the exception or signal.
public struct CrashException: Codable, Hashable, Sendable {
    public let type: String?
    public let signal: String?
    public let subtype: String?
    public let codes: String?
    public let termination: String?

    public init(type: String? = nil, signal: String? = nil, subtype: String? = nil, codes: String? = nil, termination: String? = nil) {
        self.type = type
        self.signal = signal
        self.subtype = subtype
        self.codes = codes
        self.termination = termination
    }
}

/// One stack frame as the report wrote it.
public struct CrashFrame: Codable, Hashable, Sendable {
    public let index: Int
    public let image: String?
    public let symbol: String?
    public let symbolOffset: Int?
    public let imageOffset: Int64?
    public let file: String?
    public let line: Int?
    /// The source line, as read, when the frame came from text (Android).
    public let raw: String?

    public init(
        index: Int,
        image: String? = nil,
        symbol: String? = nil,
        symbolOffset: Int? = nil,
        imageOffset: Int64? = nil,
        file: String? = nil,
        line: Int? = nil,
        raw: String? = nil
    ) {
        self.index = index
        self.image = image
        self.symbol = symbol
        self.symbolOffset = symbolOffset
        self.imageOffset = imageOffset
        self.file = file
        self.line = line
        self.raw = raw
    }

    /// `File.swift:142` when the report located the frame in source.
    public var sourceLocation: String? {
        guard let file else { return nil }
        return line.map { "\(file):\($0)" } ?? file
    }
}

public struct CrashThread: Codable, Hashable, Sendable {
    public let index: Int?
    public let name: String?
    public let queue: String?
    public let frames: [CrashFrame]

    public init(index: Int? = nil, name: String? = nil, queue: String? = nil, frames: [CrashFrame]) {
        self.index = index
        self.name = name
        self.queue = queue
        self.frames = frames
    }
}

public struct CrashApplicationInfo: Codable, Hashable, Sendable {
    public let version: String?
    public let build: String?

    public init(version: String? = nil, build: String? = nil) {
        self.version = version
        self.build = build
    }
}

/// Where a piece of the crash came from, kept raw.
public struct CrashSource: Codable, Hashable, Sendable {
    public let kind: CrashSourceKind
    public let reference: String?
    /// The copy kept with the crash, relative to its folder in the collection.
    public let file: String?
    public let excerpt: String?
    public let capturedAt: Date
    public let systemReportID: String?

    public init(
        kind: CrashSourceKind,
        reference: String? = nil,
        file: String? = nil,
        excerpt: String? = nil,
        capturedAt: Date,
        systemReportID: String? = nil
    ) {
        self.kind = kind
        self.reference = reference
        self.file = file
        self.excerpt = excerpt
        self.capturedAt = capturedAt
        self.systemReportID = systemReportID
    }

    private enum CodingKeys: String, CodingKey {
        case kind, reference, file, excerpt, capturedAt
        case systemReportID = "systemReportId"
    }
}

/// The compact view: message cut to 1 KiB, the crashed thread's first 8 frames, then those the
/// report located in source (at most 16).
public struct CrashSummary: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let deviceID: String
    public let applicationID: String?
    public let processName: String
    public let processID: Int32?
    public let processRole: CrashProcessRole
    public let discovery: CrashDiscovery
    public let kind: CrashKind
    public let completeness: CrashCompleteness
    public let pendingReason: CrashPendingReason?
    public let occurredAt: Date
    public let exception: CrashException?
    public let message: String?
    /// The app's version and build as the system report wrote them.
    public let application: CrashApplicationInfo?
    public let frames: [CrashFrame]

    public init(
        id: String,
        deviceID: String,
        applicationID: String?,
        processName: String,
        processID: Int32?,
        processRole: CrashProcessRole,
        discovery: CrashDiscovery,
        kind: CrashKind,
        completeness: CrashCompleteness,
        pendingReason: CrashPendingReason?,
        occurredAt: Date,
        exception: CrashException?,
        message: String?,
        application: CrashApplicationInfo? = nil,
        frames: [CrashFrame]
    ) {
        self.id = id
        self.deviceID = deviceID
        self.applicationID = applicationID
        self.processName = processName
        self.processID = processID
        self.processRole = processRole
        self.discovery = discovery
        self.kind = kind
        self.completeness = completeness
        self.pendingReason = pendingReason
        self.occurredAt = occurredAt
        self.exception = exception
        self.message = message
        self.application = application
        self.frames = frames
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case deviceID = "deviceId"
        case applicationID = "applicationId"
        case processName
        case processID = "pid"
        case processRole, discovery, kind, completeness, pendingReason, occurredAt, exception, message, application, frames
    }

    /// The first line to show: the message's first line, else exception and signal, as written.
    /// Nil when the crash carries neither (the caller says so in its own words).
    public var headline: String? {
        if let message, let first = message.split(separator: "\n").first { return String(first) }
        let parts = [exception?.type, exception?.signal].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}

/// A crash with everything the collection holds.
public struct CrashReport: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let deviceID: String
    public let applicationID: String?
    public let processName: String
    public let processID: Int32?
    public let processRole: CrashProcessRole
    public let discovery: CrashDiscovery
    public let kind: CrashKind
    public let completeness: CrashCompleteness
    public let pendingReason: CrashPendingReason?
    public let occurredAt: Date
    public let exception: CrashException?
    public let message: String?
    public let crashedThread: CrashThread?
    public let exceptionFrames: [CrashFrame]?
    public let javascriptFrames: [JavaScriptStackFrame]?
    public let application: CrashApplicationInfo?
    public let osVersion: String?
    public let systemReportID: String?
    public let sources: [CrashSource]

    public init(
        id: String,
        deviceID: String,
        applicationID: String?,
        processName: String,
        processID: Int32?,
        processRole: CrashProcessRole,
        discovery: CrashDiscovery,
        kind: CrashKind,
        completeness: CrashCompleteness,
        pendingReason: CrashPendingReason?,
        occurredAt: Date,
        exception: CrashException?,
        message: String?,
        crashedThread: CrashThread?,
        exceptionFrames: [CrashFrame]?,
        javascriptFrames: [JavaScriptStackFrame]?,
        application: CrashApplicationInfo?,
        osVersion: String?,
        systemReportID: String?,
        sources: [CrashSource]
    ) {
        self.id = id
        self.deviceID = deviceID
        self.applicationID = applicationID
        self.processName = processName
        self.processID = processID
        self.processRole = processRole
        self.discovery = discovery
        self.kind = kind
        self.completeness = completeness
        self.pendingReason = pendingReason
        self.occurredAt = occurredAt
        self.exception = exception
        self.message = message
        self.crashedThread = crashedThread
        self.exceptionFrames = exceptionFrames
        self.javascriptFrames = javascriptFrames
        self.application = application
        self.osVersion = osVersion
        self.systemReportID = systemReportID
        self.sources = sources
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case deviceID = "deviceId"
        case applicationID = "applicationId"
        case processName
        case processID = "pid"
        case processRole, discovery, kind, completeness, pendingReason, occurredAt, exception, message
        case crashedThread, exceptionFrames, javascriptFrames, application, osVersion
        case systemReportID = "systemReportId"
        case sources
    }
}

/// Which crashes a listing means. System processes appear only when asked.
public struct CrashListQuery: Codable, Hashable, Sendable {
    public var deviceID: String?
    public var applicationID: String?
    public var since: Date?
    public var includeSystem: Bool
    public var limit: Int?

    public init(
        deviceID: String? = nil,
        applicationID: String? = nil,
        since: Date? = nil,
        includeSystem: Bool = false,
        limit: Int? = nil
    ) {
        self.deviceID = deviceID
        self.applicationID = applicationID
        self.since = since
        self.includeSystem = includeSystem
        self.limit = limit
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case applicationID = "applicationId"
        case since, includeSystem, limit
    }

    /// `30s`, `10m`, `2h`, `1d` back from `now`, or an ISO 8601 instant — what the CLI's `--since`
    /// and the MCP tool's `since` accept.
    public static func since(parsing text: String, now: Date = Date()) throws -> Date {
        let units: [Character: Double] = ["s": 1, "m": 60, "h": 3_600, "d": 86_400]
        if let unit = text.last, let seconds = units[unit], let value = Double(text.dropLast()), value >= 0, value.isFinite {
            return now.addingTimeInterval(-value * seconds)
        }
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text) { return date }
        if let date = try? Date.ISO8601FormatStyle().parse(text) { return date }
        throw TrailClientError(
            code: .invalidArgument,
            message: "since takes a duration (30s, 10m, 2h, 1d) or an ISO 8601 instant.",
            details: [.init(key: "since", value: text)]
        )
    }
}

public struct CrashListResult: Codable, Hashable, Sendable {
    public let crashes: [CrashSummary]
    public let metadata: ResponseMetadata

    public init(crashes: [CrashSummary], metadata: ResponseMetadata) {
        self.crashes = crashes
        self.metadata = metadata
    }
}

public struct CrashReadResult: Codable, Hashable, Sendable {
    public let summary: CrashSummary
    /// Only with `CrashDetail.full`.
    public let report: CrashReport?
    /// The crash's folder on the daemon's host; a source's `file` is relative to it.
    public let path: String
    public let metadata: ResponseMetadata

    public init(summary: CrashSummary, report: CrashReport?, path: String, metadata: ResponseMetadata) {
        self.summary = summary
        self.report = report
        self.path = path
        self.metadata = metadata
    }
}

public struct CrashExportResult: Codable, Hashable, Sendable {
    public let crashID: String
    /// The folder written, on the daemon's host.
    public let path: String
    /// Relative to `path`.
    public let files: [String]
    public let metadata: ResponseMetadata

    public init(crashID: String, path: String, files: [String], metadata: ResponseMetadata) {
        self.crashID = crashID
        self.path = path
        self.files = files
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case crashID = "crashId"
        case path, files, metadata
    }
}

/// What a deletion means: these ids, or every crash a filter admits.
public enum CrashDeletion: Hashable, Sendable {
    case ids([String])
    case matching(deviceID: String?, applicationID: String?, includeSystem: Bool)
}

public struct CrashDeleteResult: Codable, Hashable, Sendable {
    public let deleted: [String]
    public let metadata: ResponseMetadata

    public init(deleted: [String], metadata: ResponseMetadata) {
        self.deleted = deleted
        self.metadata = metadata
    }
}

/// A crash created or changed, as the device observation stream sends it.
public struct CrashChange: Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable {
        case created
        case updated
    }

    public let kind: Kind
    public let crash: CrashSummary

    public init(kind: Kind, crash: CrashSummary) {
        self.kind = kind
        self.crash = crash
    }
}
