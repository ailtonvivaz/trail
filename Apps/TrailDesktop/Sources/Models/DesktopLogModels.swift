import Foundation
import TrailClient

enum DesktopToolOperationStatus: String, Hashable, Sendable {
    case ready
    case degraded
    case unavailable
}

struct DesktopToolDiagnostic: Hashable, Sendable {
    let code: String
    let message: String
}

struct DesktopToolOperationAvailability: Hashable, Sendable {
    let status: DesktopToolOperationStatus
    let diagnostic: DesktopToolDiagnostic?

    var isReady: Bool { status == .ready }
}

struct DesktopLogsCapability: Hashable, Sendable {
    let backfill: DesktopToolOperationAvailability
    let follow: DesktopToolOperationAvailability

    var hasReadyOperation: Bool { backfill.isReady || follow.isReady }
    var isDegraded: Bool { !backfill.isReady || !follow.isReady }
}

enum DesktopLogSeverity: String, CaseIterable, Hashable, Sendable, Identifiable {
    case critical
    case error
    case warning
    case notice
    case info
    case debug
    case trace
    case unknown

    var id: Self { self }

    var symbol: String {
        switch self {
        case .critical: "C"
        case .error: "E"
        case .warning: "W"
        case .notice: "N"
        case .info: "I"
        case .debug: "D"
        case .trace: "T"
        case .unknown: "?"
        }
    }

    var localizedTitle: LocalizedStringResource {
        switch self {
        case .critical: "logs.severity.critical"
        case .error: "logs.severity.error"
        case .warning: "logs.severity.warning"
        case .notice: "logs.severity.notice"
        case .info: "logs.severity.info"
        case .debug: "logs.severity.debug"
        case .trace: "logs.severity.trace"
        case .unknown: "logs.severity.unknown"
        }
    }
}

/// Where an entry came from: the platform log, or a React Native app's JavaScript console
enum DesktopLogSource: String, CaseIterable, Hashable, Sendable, Identifiable {
    case system
    case javascript

    var id: Self { self }

    var localizedTitle: LocalizedStringResource {
        switch self {
        case .system: "logs.source.system"
        case .javascript: "logs.source.javascript"
        }
    }
}

struct DesktopJavaScriptFrame: Hashable, Sendable {
    let functionName: String?
    let path: String?
    let line: Int?
    let column: Int?
    /// Outside the app's own code (React, polyfills, node_modules), as Metro marks it.
    let isInternal: Bool

    /// `Network.tsx:72` — the file name and line a reader looks for.
    var shortLocation: String? {
        guard let path else { return nil }
        let name = (path as NSString).lastPathComponent
        return line.map { "\(name):\($0)" } ?? name
    }

    /// `/…/Network.tsx:72:19`, to copy or open.
    var fullLocation: String? {
        guard let path else { return nil }
        return [path, line.map(String.init), column.map(String.init)].compactMap { $0 }.joined(separator: ":")
    }
}

struct DesktopJavaScriptDetail: Hashable, Sendable {
    let consoleType: String?
    let isException: Bool
    let stack: [DesktopJavaScriptFrame]

    /// The first frame in the app's own code, else the first frame.
    var origin: DesktopJavaScriptFrame? {
        stack.first { !$0.isInternal } ?? stack.first
    }
}

struct DesktopLogEntry: Hashable, Sendable {
    let raw: String
    let sourceTimestamp: String?
    let sourceLevel: String?
    let severity: DesktopLogSeverity
    let message: String
    let tag: String?
    let process: String?
    let subsystem: String?
    let category: String?
    let processID: Int?
    let threadID: Int?
    /// Decided once at ingestion, so a list row never scans a 2 MB message.
    let shape: DesktopLogMessageShape
    var source: DesktopLogSource = .system
    var javascript: DesktopJavaScriptDetail?

    init(_ value: LogEntry) {
        raw = value.raw
        sourceTimestamp = value.sourceTimestamp
        sourceLevel = value.sourceLevel
        severity = switch value.severity {
        case .critical: .critical
        case .error: .error
        case .warning: .warning
        case .notice: .notice
        case .info: .info
        case .debug: .debug
        case .trace: .trace
        case .unknown: .unknown
        }
        message = value.message
        tag = value.tag
        process = value.process
        subsystem = value.subsystem
        category = value.category
        processID = value.processID
        threadID = value.threadID
        shape = DesktopLogMessageShape(value.message)
        source = value.source == .javascript ? .javascript : .system
        javascript = value.javascript.map { detail in
            DesktopJavaScriptDetail(
                consoleType: detail.consoleType,
                isException: detail.isException,
                stack: detail.stack.map {
                    DesktopJavaScriptFrame(
                        functionName: $0.functionName, path: $0.url, line: $0.line, column: $0.column,
                        isInternal: $0.isInternal
                    )
                }
            )
        }
    }

    init(
        raw: String,
        sourceTimestamp: String? = nil,
        sourceLevel: String? = nil,
        severity: DesktopLogSeverity,
        message: String,
        tag: String? = nil,
        process: String? = nil,
        subsystem: String? = nil,
        category: String? = nil,
        processID: Int? = nil,
        threadID: Int? = nil
    ) {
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
        shape = DesktopLogMessageShape(message)
    }

    var context: String? {
        category ?? tag ?? subsystem ?? process
    }
}

/// What a log message carries and how the list shows it: a one-line head and a size badge.
struct DesktopLogMessageShape: Hashable, Sendable {
    enum Payload: Hashable, Sendable {
        case line
        case text(lines: Int)
        /// `offset` is the UTF-8 offset where the JSON starts ("Response /v2/…: {…}").
        case json(offset: Int)
    }

    /// The list never lays out more than this many characters of a message.
    static let previewCharacters = 300
    /// Past this the detail shows only the head and offers the editor.
    static let inlineBytes = 1_000_000
    static let headBytes = 250_000
    /// Bigger JSON is recognized by its brackets only; parsing it at ingestion would stall the stream.
    private static let parsedJSONBytes = 1_000_000

    let payload: Payload
    let bytes: Int
    let preview: String

    init(_ message: String) {
        let utf8 = Array(message.utf8)
        bytes = utf8.count
        preview = String(message.prefix(Self.previewCharacters))
            .replacingOccurrences(of: "\n", with: " ⏎ ")
        payload = Self.detect(utf8)
    }

    var isLarge: Bool { bytes > Self.inlineBytes }

    var isJSON: Bool {
        if case .json = payload { true } else { false }
    }

    private static func detect(_ utf8: [UInt8]) -> Payload {
        let open = utf8.firstIndex { $0 == UInt8(ascii: "{") || $0 == UInt8(ascii: "[") }
        if let start = open, utf8.count - start > 1 {
            let last = utf8.lastIndex { !$0.isASCIIWhitespace }
            let closes = last.map { utf8[$0] == UInt8(ascii: "}") || utf8[$0] == UInt8(ascii: "]") } ?? false
            if closes {
                if utf8.count > parsedJSONBytes { return .json(offset: start) }
                if (try? JSONSerialization.jsonObject(with: Data(utf8[start...]), options: [.fragmentsAllowed])) != nil {
                    return .json(offset: start)
                }
            }
        }
        let lines = utf8.lazy.filter { $0 == UInt8(ascii: "\n") }.count + 1
        return lines > 1 ? .text(lines: lines) : .line
    }
}

private extension UInt8 {
    var isASCIIWhitespace: Bool {
        self == 0x20 || self == 0x0A || self == 0x0D || self == 0x09
    }
}

struct DesktopLogBackfill: Hashable, Sendable {
    let entries: [DesktopLogEntry]
    let truncated: Bool
    let droppedLineCount: Int
    let diagnosticCodes: [String]
    /// Where the log Trail kept of a physical iPhone starts; nil when the source has no such bound.
    var coverageStart: Date? = nil
}

/// The device's own log archive an export wrote (physical iPhone only).
struct DesktopLogArchiveExport: Hashable, Sendable {
    /// The `.logarchive` folder on this Mac.
    let path: String
    let bytes: Int
}

struct DesktopLogRecord: Identifiable, Hashable, Sendable {
    let id: UInt64
    let sourceSequence: UInt64?
    let entry: DesktopLogEntry

    /// A record never changes and its id is unique for the controller's lifetime (monotonic, never
    /// reset), so the id alone is its identity. Comparing whole entries made every render of a
    /// ten-thousand-line list compare every line's strings (slow on a physical iPhone's log).
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

enum DesktopLogDropReason: String, Hashable, Sendable {
    case bufferOverflow = "buffer_overflow"
    case malformedSourceLine = "malformed_source_line"
    case oversizedSourceLine = "oversized_source_line"
}

enum DesktopLogFollowEvent: Hashable, Sendable {
    case entry(sequence: UInt64, entry: DesktopLogEntry)
    case dropped(sequence: UInt64, count: Int, reason: DesktopLogDropReason)
    case closed(sequence: UInt64, reason: String)
}

struct DesktopLogFollowSubscription: Sendable {
    let sessionID: String
    let generation: UInt64
    let events: AsyncThrowingStream<DesktopLogFollowEvent, any Error>
    private let closeOperation: @Sendable () async throws -> Void

    init(
        sessionID: String,
        generation: UInt64,
        events: AsyncThrowingStream<DesktopLogFollowEvent, any Error>,
        close: @escaping @Sendable () async throws -> Void
    ) {
        self.sessionID = sessionID
        self.generation = generation
        self.events = events
        self.closeOperation = close
    }

    func close() async throws {
        try await closeOperation()
    }
}

enum LogsPresentationState: Hashable, Sendable {
    case idle
    case requiresApplication
    case loading
    case live
    case reconnecting(attempt: Int)
    case finite
    case closed
    case unavailable(PresentationError)
    case failed(PresentationError)
}
