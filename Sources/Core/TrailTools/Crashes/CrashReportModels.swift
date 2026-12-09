import Foundation
import TrailRuntime

/// What kind of death a crash was, read from an explicit field of its evidence — never guessed.
///
/// A crash's kind only rises as evidence arrives (`unknown` → `signal` → …); see `precedence`.
public enum CrashKind: String, Codable, Hashable, Sendable, CaseIterable {
    /// Only a signal/exception type is known (iOS `.ips` without a language-level cause).
    case signal
    /// An uncaught Objective-C exception (`*** Terminating app…` or `lastExceptionBacktrace`).
    case objcException = "objc_exception"
    /// A Swift runtime trap with its `Fatal error:` message.
    case swiftFatal = "swift_fatal"
    /// An uncaught Java/Kotlin exception (`FATAL EXCEPTION`).
    case javaException = "java_exception"
    /// A native signal on Android (debuggerd, tombstone, `data_app_native_crash`).
    case nativeSignal = "native_signal"
    /// An ANR the system itself declared (`data_app_anr`).
    case anr
    /// A JavaScript fatal that took the native process down (`RCTFatal`, `JavascriptException`).
    case jsFatal = "js_fatal"
    /// The process died unexpectedly and nothing yet says how.
    case unknown

    /// The more specific evidence wins when two apply.
    public var precedence: Int {
        switch self {
        case .unknown: 0
        case .signal, .nativeSignal: 1
        case .anr: 2
        case .swiftFatal, .objcException, .javaException: 3
        case .jsFatal: 4
        }
    }

    /// The kind that `self` becomes once `other` is also known.
    public func raised(to other: CrashKind) -> CrashKind {
        other.precedence > precedence ? other : self
    }
}

public enum CrashCompleteness: String, Codable, Hashable, Sendable, CaseIterable {
    /// Known from the death itself (and the process's own log); the system report is not in yet.
    case provisional
    /// The system report is attached.
    case complete
}

/// Why a provisional crash is still provisional.
public enum CrashPendingReason: String, Codable, Hashable, Sendable, CaseIterable {
    case awaitingSystemReport = "awaiting_system_report"
    /// The deadline passed and no system report matched; the crash stays provisional.
    case systemReportNotFound = "system_report_not_found"
}

/// Whose process died: an app the user installed, or part of the system. Read from what
/// the system declared (iOS `is_first_party` / missing bundle id, Android `system_*` dropbox tag).
public enum CrashProcessRole: String, Codable, Hashable, Sendable, CaseIterable {
    case application
    case system
}

/// How Trail learned about the crash.
public enum CrashDiscovery: String, Codable, Hashable, Sendable, CaseIterable {
    /// Trail saw the process die.
    case live
    /// Found in the system's reports, from a time Trail was not watching.
    case history
}

/// The platform's own words for the exception or signal, as written.
public struct CrashException: Codable, Hashable, Sendable {
    /// `EXC_BAD_ACCESS`, `java.lang.IllegalStateException`, …
    public let type: String?
    /// `SIGSEGV`, `SIGABRT`, …
    public let signal: String?
    /// `KERN_INVALID_ADDRESS at 0x10`, `SEGV_MAPERR`, …
    public let subtype: String?
    public let codes: String?
    /// iOS `termination.indicator` (`Abort trap: 6`), Android `Cause:` line.
    public let termination: String?

    public init(
        type: String? = nil,
        signal: String? = nil,
        subtype: String? = nil,
        codes: String? = nil,
        termination: String? = nil
    ) {
        self.type = type.nonEmpty
        self.signal = signal.nonEmpty
        self.subtype = subtype.nonEmpty
        self.codes = codes.nonEmpty
        self.termination = termination.nonEmpty
    }

    /// Fills only what `self` does not already say: evidence adds, never overwrites.
    public func merged(with other: CrashException?) -> CrashException {
        guard let other else { return self }
        return CrashException(
            type: type ?? other.type,
            signal: signal ?? other.signal,
            subtype: subtype ?? other.subtype,
            codes: codes ?? other.codes,
            termination: termination ?? other.termination
        )
    }
}

/// One stack frame as the report wrote it.
public struct CrashFrame: Codable, Hashable, Sendable {
    public let index: Int
    /// The image (library/binary) name, when the report names one.
    public let image: String?
    public let symbol: String?
    public let symbolOffset: Int?
    public let imageOffset: UInt64?
    public let file: String?
    public let line: Int?
    /// The source line when the frame came from text (Android), exactly as read.
    public let raw: String?

    public init(
        index: Int,
        image: String? = nil,
        symbol: String? = nil,
        symbolOffset: Int? = nil,
        imageOffset: UInt64? = nil,
        file: String? = nil,
        line: Int? = nil,
        raw: String? = nil
    ) {
        self.index = index
        self.image = image.nonEmpty
        self.symbol = symbol.nonEmpty
        self.symbolOffset = symbolOffset
        self.imageOffset = imageOffset
        self.file = file.nonEmpty
        self.line = line
        self.raw = raw.nonEmpty
    }

    /// Whether the report itself located the frame in source.
    public var hasSourceLocation: Bool { file != nil && line != nil }
}

public struct CrashThread: Codable, Hashable, Sendable {
    public let index: Int?
    public let name: String?
    public let queue: String?
    public let frames: [CrashFrame]

    public init(index: Int? = nil, name: String? = nil, queue: String? = nil, frames: [CrashFrame]) {
        self.index = index
        self.name = name.nonEmpty
        self.queue = queue.nonEmpty
        self.frames = frames
    }
}

public struct CrashApplicationInfo: Codable, Hashable, Sendable {
    public let version: String?
    public let build: String?

    public init(version: String? = nil, build: String? = nil) {
        self.version = version.nonEmpty
        self.build = build.nonEmpty
    }
}

public enum CrashSourceKind: String, Codable, Hashable, Sendable, CaseIterable {
    /// The host saw the process exit (iOS kqueue, Android ActivityManager).
    case processExit = "process_exit"
    /// The process's own log (os_log / logcat main).
    case processLog = "process_log"
    /// The system crash report (iOS `.ips`).
    case systemReport = "system_report"
    /// Android's `crash` log buffer.
    case crashBuffer = "crash_buffer"
    /// An Android dropbox entry.
    case dropbox
    /// An Android tombstone.
    case tombstone
}

/// Where a piece of the crash came from, kept raw.
public struct CrashSource: Codable, Hashable, Sendable {
    public static let maximumExcerptBytes = 16 * 1_024

    public let kind: CrashSourceKind
    /// The original location: a file path, `<tag>@<epoch-ms>` for dropbox, a pid for an exit.
    public let reference: String?
    /// A copy kept with the crash, relative to its folder in the collection.
    public let file: String?
    /// Raw lines, as read, cut to `maximumExcerptBytes` at a line boundary.
    public let excerpt: String?
    public let capturedAt: Date
    /// The system report's own id when this source is one: every report a crash absorbed stays
    /// known, so none comes back as a crash of its own (dedup).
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
        self.reference = reference.nonEmpty
        self.file = file.nonEmpty
        self.excerpt = excerpt.nonEmpty.map { Self.bounded($0) }
        self.capturedAt = capturedAt
        self.systemReportID = systemReportID.nonEmpty
    }

    /// The same source, now with its copy inside the collection.
    public func keptAs(_ file: String) -> CrashSource {
        CrashSource(
            kind: kind, reference: reference, file: file, excerpt: excerpt,
            capturedAt: capturedAt, systemReportID: systemReportID
        )
    }

    /// The same source, naming the system report it is.
    public func identified(as systemReportID: String) -> CrashSource {
        CrashSource(
            kind: kind, reference: reference, file: file, excerpt: excerpt,
            capturedAt: capturedAt, systemReportID: systemReportID
        )
    }

    private enum CodingKeys: String, CodingKey {
        case kind, reference, file, excerpt, capturedAt
        case systemReportID = "systemReportId"
    }

    static func bounded(_ text: String) -> String {
        guard text.utf8.count > maximumExcerptBytes else { return text }
        var kept = ""
        var used = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let cost = line.utf8.count + 1
            guard used + cost <= maximumExcerptBytes else { break }
            kept += line + "\n"
            used += cost
        }
        return kept
    }
}

/// A crash of one process on one device, raw and multi-source.
public struct CrashReport: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let deviceID: DeviceID
    public var applicationID: String?
    public var processName: String
    public var pid: Int32?
    public var processRole: CrashProcessRole
    public let discovery: CrashDiscovery
    public var kind: CrashKind
    public var completeness: CrashCompleteness
    public var pendingReason: CrashPendingReason?
    public let occurredAt: Date
    public var exception: CrashException?
    public var message: String?
    public var crashedThread: CrashThread?
    public var exceptionFrames: [CrashFrame]?
    public var javascriptFrames: [JavaScriptStackFrame]?
    public var application: CrashApplicationInfo?
    public var osVersion: String?
    /// The system report's own identity (`incident_id`, `<tag>@<epoch-ms>`): the dedup key.
    public var systemReportID: String?
    public var sources: [CrashSource]

    public init(
        id: String,
        deviceID: DeviceID,
        applicationID: String?,
        processName: String,
        pid: Int32?,
        processRole: CrashProcessRole,
        discovery: CrashDiscovery,
        kind: CrashKind,
        completeness: CrashCompleteness,
        pendingReason: CrashPendingReason? = nil,
        occurredAt: Date,
        exception: CrashException? = nil,
        message: String? = nil,
        crashedThread: CrashThread? = nil,
        exceptionFrames: [CrashFrame]? = nil,
        javascriptFrames: [JavaScriptStackFrame]? = nil,
        application: CrashApplicationInfo? = nil,
        osVersion: String? = nil,
        systemReportID: String? = nil,
        sources: [CrashSource] = []
    ) {
        self.id = id
        self.deviceID = deviceID
        self.applicationID = applicationID.nonEmpty
        self.processName = processName
        self.pid = pid
        self.processRole = processRole
        self.discovery = discovery
        self.kind = kind
        self.completeness = completeness
        self.pendingReason = completeness == .provisional ? pendingReason : nil
        self.occurredAt = occurredAt
        self.exception = exception
        self.message = message.nonEmpty
        self.crashedThread = crashedThread
        self.exceptionFrames = exceptionFrames
        self.javascriptFrames = javascriptFrames
        self.application = application
        self.osVersion = osVersion.nonEmpty
        self.systemReportID = systemReportID.nonEmpty
        self.sources = sources
    }

    /// Every system report this crash absorbed (its own and any second one).
    public var knownSystemReportIDs: Set<String> {
        var ids = Set(sources.compactMap(\.systemReportID))
        if let systemReportID { ids.insert(systemReportID) }
        return ids
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case deviceID = "deviceId"
        case applicationID = "applicationId"
        case processName, pid, processRole, discovery, kind, completeness, pendingReason
        case occurredAt, exception, message, crashedThread, exceptionFrames, javascriptFrames
        case application, osVersion
        case systemReportID = "systemReportId"
        case sources
    }
}

/// The compact view an agent or a terminal gets by default.
public struct CrashReportSummary: Codable, Hashable, Sendable {
    public static let maximumMessageBytes = 1_024
    public static let leadingFrameCount = 8
    public static let maximumFrames = 16

    public let id: String
    public let deviceID: DeviceID
    public let applicationID: String?
    public let processName: String
    public let pid: Int32?
    public let processRole: CrashProcessRole
    public let discovery: CrashDiscovery
    public let kind: CrashKind
    public let completeness: CrashCompleteness
    public let pendingReason: CrashPendingReason?
    public let occurredAt: Date
    public let exception: CrashException?
    public let message: String?
    /// The app's version and build as the system report wrote them (the build that crashed).
    public let application: CrashApplicationInfo?
    /// The first frames of the crashed thread, then those the report located in source.
    public let frames: [CrashFrame]

    public init(_ report: CrashReport) {
        id = report.id
        deviceID = report.deviceID
        applicationID = report.applicationID
        processName = report.processName
        pid = report.pid
        processRole = report.processRole
        discovery = report.discovery
        kind = report.kind
        completeness = report.completeness
        pendingReason = report.pendingReason
        occurredAt = report.occurredAt
        exception = report.exception
        message = report.message.map { Self.prefix($0, bytes: Self.maximumMessageBytes) }
        application = report.application
        frames = Self.frames(of: report)
    }

    static func frames(of report: CrashReport) -> [CrashFrame] {
        let all = report.crashedThread?.frames ?? []
        var picked = Array(all.prefix(leadingFrameCount))
        var seen = Set(picked.map(\.index))
        for frame in all.dropFirst(leadingFrameCount) where frame.hasSourceLocation {
            guard picked.count < maximumFrames else { break }
            if seen.insert(frame.index).inserted { picked.append(frame) }
        }
        return picked
    }

    /// The first line to show for the crash: its message, else exception and signal.
    public var headline: String {
        if let message, let first = message.split(separator: "\n").first { return String(first) }
        let parts = [exception?.type, exception?.signal].compactMap { $0 }
        return parts.isEmpty ? "process exited" : parts.joined(separator: " ")
    }

    /// `text` cut to at most `bytes` UTF-8 bytes, on a character boundary.
    public static func prefix(_ text: String, bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        var result = ""
        var used = 0
        for character in text {
            let cost = String(character).utf8.count
            guard used + cost <= bytes else { break }
            result.append(character)
            used += cost
        }
        return result
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case deviceID = "deviceId"
        case applicationID = "applicationId"
        case processName, pid, processRole, discovery, kind, completeness, pendingReason
        case occurredAt, exception, message, application, frames
    }
}

extension Optional where Wrapped == String {
    /// Nil for nil or an empty/blank string: an empty field says nothing.
    var nonEmpty: String? {
        guard let self, !self.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return self
    }
}
