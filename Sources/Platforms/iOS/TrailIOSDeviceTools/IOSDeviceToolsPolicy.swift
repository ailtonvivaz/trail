import TrailTools

/// Bounded execution policy for the physical iPhone's tool providers. Describes host-process and memory limits,
/// not product-visible input.
public struct IOSDeviceToolsPolicy: Sendable, Hashable {
    /// Most bytes of the device's log archive one backfill asks for (the library holds it in memory).
    public let logArchiveSizeLimitBytes: UInt64
    /// Deadline of each host command of a backfill (`tar`, `log show`).
    public let hostCommandTimeoutNanoseconds: UInt64
    /// Maximum stderr prefix retained privately for diagnostics.
    public let standardErrorLimitBytes: Int
    /// Maximum UTF-8 byte length accepted from one raw `log show` line.
    public let maxLogLineBytes: Int
    /// Preferred number of newest raw lines retained before parsing; raised to the request's limit, never above
    /// `maximumRawLogTailCapacity`.
    public let rawLogTailCapacity: Int
    /// Most lines the in-memory log ring of one Session generation keeps.
    public let logRingMaximumLines: Int
    /// Most bytes (raw line plus message) the log ring keeps; the oldest lines go first.
    public let logRingMaximumBytes: Int
    /// Most bytes of the device's log archive one explicit export asks for (the library holds it in memory).
    public let logExportSizeLimitBytes: UInt64
    /// Deadline of the export's host command (`tar` unpacking an archive of hundreds of MB).
    public let logExportCommandTimeoutNanoseconds: UInt64

    public static let maximumRawLogTailCapacity = 10_000

    public init(
        logArchiveSizeLimitBytes: UInt64 = 64 * 1_024 * 1_024,
        hostCommandTimeoutNanoseconds: UInt64 = 60_000_000_000,
        standardErrorLimitBytes: Int = 64 * 1_024,
        maxLogLineBytes: Int = 256 * 1_024,
        rawLogTailCapacity: Int = 1_000,
        logRingMaximumLines: Int = 20_000,
        logRingMaximumBytes: Int = 16 * 1_024 * 1_024,
        logExportSizeLimitBytes: UInt64 = 1_024 * 1_024 * 1_024,
        logExportCommandTimeoutNanoseconds: UInt64 = 300_000_000_000
    ) {
        self.logArchiveSizeLimitBytes = logArchiveSizeLimitBytes
        self.hostCommandTimeoutNanoseconds = hostCommandTimeoutNanoseconds
        self.standardErrorLimitBytes = standardErrorLimitBytes
        self.maxLogLineBytes = maxLogLineBytes
        self.rawLogTailCapacity = rawLogTailCapacity
        self.logRingMaximumLines = max(1, logRingMaximumLines)
        self.logRingMaximumBytes = max(1, logRingMaximumBytes)
        self.logExportSizeLimitBytes = logExportSizeLimitBytes
        self.logExportCommandTimeoutNanoseconds = logExportCommandTimeoutNanoseconds
    }

    /// Raw lines to keep for `request`: its limit plus the two control records `log show` may append, never more
    /// than the maximum.
    func rawTailCapacity(for request: LogBackfillRequest) -> Int {
        let controlSlots = 2
        let minimum = min(Self.maximumRawLogTailCapacity, request.limit + controlSlots)
        let configured = min(Self.maximumRawLogTailCapacity, max(1, rawLogTailCapacity))
        return max(minimum, configured)
    }
}
