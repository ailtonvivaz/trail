import Foundation

/// One log entry of the device's `os_trace_relay`, as the Rust library delivers it.
public struct IOSDeviceLogEntry: Sendable, Hashable, Codable {
    public let pid: UInt32
    public let threadId: UInt64
    /// Microseconds since the unix epoch.
    public let timestampMicros: Int64
    /// `notice`, `info`, `debug`, `error`, `fault` or `other`.
    public let level: String
    public let process: String
    public let processPath: String
    public let image: String
    public let subsystem: String?
    public let category: String?
    public let message: String
    /// The library cut the message (it was longer than the per-entry limit).
    public let truncated: Bool

    public init(
        pid: UInt32,
        threadId: UInt64 = 0,
        timestampMicros: Int64,
        level: String,
        process: String,
        processPath: String = "",
        image: String = "",
        subsystem: String? = nil,
        category: String? = nil,
        message: String,
        truncated: Bool = false
    ) {
        self.pid = pid
        self.threadId = threadId
        self.timestampMicros = timestampMicros
        self.level = level
        self.process = process
        self.processPath = processPath
        self.image = image
        self.subsystem = subsystem
        self.category = category
        self.message = message
        self.truncated = truncated
    }
}

/// What one element of the log channel carries: a batch of entries plus what was lost since the previous batch.
public struct IOSDeviceLogBatch: Sendable, Hashable, Codable {
    public let entries: [IOSDeviceLogEntry]
    /// Entries the library dropped because its bounded queue was full (the host consumed too slowly).
    public let dropped: Int
    /// Packets from the device that did not decode.
    public let malformed: Int

    public init(entries: [IOSDeviceLogEntry], dropped: Int = 0, malformed: Int = 0) {
        self.entries = entries
        self.dropped = dropped
        self.malformed = malformed
    }

    /// The batch of a channel element; throws when the element is not a batch.
    public static func decode(_ element: Data) throws -> IOSDeviceLogBatch {
        try JSONDecoder().decode(IOSDeviceLogBatch.self, from: element)
    }
}

/// The device's logs: the live stream and the finite archive, over the Rust library's `os_trace_relay`
/// client. Separate from `IOSDeviceServices` so the log slice adds nothing to the contract the others share;
/// `IDeviceGeneration` implements both. Every method throws `IOSDeviceServiceFailure`.
public protocol IOSDeviceLogServices: Sendable {
    /// Opens the live stream. `pid` filters on the device (only that process); `nil` streams the whole device.
    /// `events` is called from the generation's thread with `.element` = one `IOSDeviceLogBatch` (JSON), then
    /// `.ended`; it must not block. `close()` of the channel ends the stream: no event after it returns.
    func openLogStream(
        pid: UInt32?,
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel

    /// Writes the device's log archive from `since` on, at most `sizeLimitBytes`, to `destination`: the tar stream
    /// of a `.logarchive` the device builds. Returns the bytes written.
    func writeLogArchive(since: Date, sizeLimitBytes: UInt64, to destination: URL) async throws -> Int
}

/// The Session connection of a physical iPhone, as the tool providers see it: the typed device tools and the log
/// tools of its generation. Narrow on purpose: providers borrow it through
/// `DeviceSessionAccess.withPlatformConnection` and never keep it.
public protocol IOSDeviceLogsConnection: Sendable {
    /// Apps and processes, for resolving an application to its pid.
    func deviceServices() throws -> any IOSDeviceServices
    func logServices() throws -> any IOSDeviceLogServices
    /// Fires when Trail acted on the device (launch, activation, URL, input): the log companion's cue to look for the
    /// application's process again. No timer does it.
    var activity: IOSDeviceActivitySignal { get }
    /// The Session's selected application (the app under test), nil when none.
    func selectedApplicationID() async -> String?
    /// What tool providers keep for this generation (the log ring).
    var attachments: IOSDeviceGenerationAttachments { get }
}

extension IOSDeviceLogsConnection {
    /// A connection that does not signal or select (a test fake): nothing fires and no app is under test.
    public var activity: IOSDeviceActivitySignal { IOSDeviceActivitySignal() }
    public func selectedApplicationID() async -> String? { nil }
    /// A connection without storage gets a fresh one per call: nothing is shared, so nothing is wrongly kept.
    public var attachments: IOSDeviceGenerationAttachments { IOSDeviceGenerationAttachments() }
}
