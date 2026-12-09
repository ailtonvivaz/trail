/// Bounded execution policy for native iOS Simulator Tools operations.
///
/// The policy belongs to the adapter rather than `TrailTools`: its values describe
/// host-process and memory limits, not product-visible input. A caller may tune the
/// policy for a controlled test fixture, but every effective raw-log tail remains
/// capped so a verbose Simulator cannot grow an unbounded in-memory backfill.
public struct IOSSimulatorToolsPolicy: Sendable, Hashable {
    /// Deadline for `launchctl list` when resolving an application-scoped log target.
    public let launchctlTimeoutNanoseconds: UInt64

    /// Deadline for one finite `log show` backfill.
    public let logBackfillTimeoutNanoseconds: UInt64

    /// Maximum stderr prefix retained privately for native-command diagnostics.
    public let standardErrorLimitBytes: Int

    /// Maximum UTF-8 byte length accepted from one raw unified-log line.
    public let maxLogLineBytes: Int

    /// Preferred number of newest raw log lines retained before parsing.
    ///
    /// The effective capacity is raised to a request's accepted-entry limit and
    /// never exceeds `maximumRawLogTailCapacity`.
    public let rawLogTailCapacity: Int

    /// Deadline for resolving one application's data container through CoreSimulator.
    public let appDataContainerTimeoutNanoseconds: UInt64

    /// Deadline for one finite environment mutation such as Location set/clear.
    public let environmentMutationTimeoutNanoseconds: UInt64

    /// Deadline for one finite hook configuration or probe command.
    public let hooksCommandTimeoutNanoseconds: UInt64

    public init(
        launchctlTimeoutNanoseconds: UInt64 = 5_000_000_000,
        logBackfillTimeoutNanoseconds: UInt64 = 10_000_000_000,
        standardErrorLimitBytes: Int = 64 * 1_024,
        maxLogLineBytes: Int = 256 * 1_024,
        rawLogTailCapacity: Int = 1_000,
        appDataContainerTimeoutNanoseconds: UInt64 = 5_000_000_000,
        environmentMutationTimeoutNanoseconds: UInt64 = 10_000_000_000,
        hooksCommandTimeoutNanoseconds: UInt64 = 8_000_000_000
    ) {
        self.launchctlTimeoutNanoseconds = launchctlTimeoutNanoseconds
        self.logBackfillTimeoutNanoseconds = logBackfillTimeoutNanoseconds
        self.standardErrorLimitBytes = standardErrorLimitBytes
        self.maxLogLineBytes = maxLogLineBytes
        self.rawLogTailCapacity = rawLogTailCapacity
        self.appDataContainerTimeoutNanoseconds = appDataContainerTimeoutNanoseconds
        self.environmentMutationTimeoutNanoseconds = environmentMutationTimeoutNanoseconds
        self.hooksCommandTimeoutNanoseconds = hooksCommandTimeoutNanoseconds
    }

    /// Hard ceiling independent from external input or test configuration.
    public static let maximumRawLogTailCapacity = 10_000
}
