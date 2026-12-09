public struct RuntimePolicy: Sendable, Hashable {
    public let discoveryDeadlineNanoseconds: UInt64
    public let runnerColdBuildDeadlineNanoseconds: UInt64
    public let artifactVerificationDeadlineNanoseconds: UInt64
    /// `xcodebuild -version` and `xcrun --show-sdk-*` before a Runner build. Cold, on a slow Mac
    /// (measured in a macOS 26 VM), the first `xcodebuild -version` alone takes more than ten
    /// seconds, so the verification deadline refused every build before it started.
    public let toolchainProbeDeadlineNanoseconds: UInt64
    public let installationDeadlineNanoseconds: UInt64
    public let runnerStartDeadlineNanoseconds: UInt64
    public let connectionDeadlineNanoseconds: UInt64
    public let handshakeDeadlineNanoseconds: UInt64
    public let pingDeadlineNanoseconds: UInt64
    public let cancellationGraceNanoseconds: UInt64
    public let resourceCleanupDeadlineNanoseconds: UInt64
    public let retirementDeadlineNanoseconds: UInt64
    public let idleRetentionNanoseconds: UInt64
    public let shutdownOwnerDrainNanoseconds: UInt64
    public let shutdownSlotTeardownNanoseconds: UInt64
    public let applicationContextHeartbeatNanoseconds: UInt64
    public let applicationContextDegradedPollNanoseconds: UInt64
    /// Ceiling of the degraded re-read delay, which doubles from `applicationContextDegradedPollNanoseconds`.
    public let applicationContextDegradedCeilingNanoseconds: UInt64
    /// Safety-net period of the power watch: it reads each device with a Session on every device
    /// catalog change signal, and at this interval for a change no signal reported.
    public let devicePowerWatchIntervalNanoseconds: UInt64
    /// How long a requested device waits between reconnection attempts when no availability
    /// signal arrives first (`DeviceUsageKeeper`).
    public let usageReconnectIntervalNanoseconds: UInt64
    /// Ceiling of the reconnection delay, which doubles from `usageReconnectIntervalNanoseconds`.
    public let usageReconnectCeilingNanoseconds: UInt64
    /// How long a Session must stay open to count as stable and reset the reconnection backoff.
    public let usageStableSessionNanoseconds: UInt64
    /// How long a present device may fail to hold a stable Session before the request gives up
    /// (`.failed`); time the device is away does not count.
    public let usageGiveUpNanoseconds: UInt64

    public init(
        discoveryDeadlineNanoseconds: UInt64 = 10_000_000_000,
        runnerColdBuildDeadlineNanoseconds: UInt64 = 900_000_000_000,
        artifactVerificationDeadlineNanoseconds: UInt64 = 10_000_000_000,
        toolchainProbeDeadlineNanoseconds: UInt64 = 60_000_000_000,
        installationDeadlineNanoseconds: UInt64 = 120_000_000_000,
        runnerStartDeadlineNanoseconds: UInt64 = 60_000_000_000,
        connectionDeadlineNanoseconds: UInt64 = 15_000_000_000,
        handshakeDeadlineNanoseconds: UInt64 = 10_000_000_000,
        pingDeadlineNanoseconds: UInt64 = 5_000_000_000,
        cancellationGraceNanoseconds: UInt64 = 2_000_000_000,
        resourceCleanupDeadlineNanoseconds: UInt64 = 10_000_000_000,
        retirementDeadlineNanoseconds: UInt64 = 60_000_000_000,
        idleRetentionNanoseconds: UInt64 = 60_000_000_000,
        shutdownOwnerDrainNanoseconds: UInt64 = 10_000_000_000,
        shutdownSlotTeardownNanoseconds: UInt64 = 60_000_000_000,
        applicationContextHeartbeatNanoseconds: UInt64 = 10_000_000_000,
        applicationContextDegradedPollNanoseconds: UInt64 = 2_000_000_000,
        devicePowerWatchIntervalNanoseconds: UInt64 = 5_000_000_000,
        usageReconnectIntervalNanoseconds: UInt64 = 5_000_000_000,
        applicationContextDegradedCeilingNanoseconds: UInt64 = 30_000_000_000,
        usageReconnectCeilingNanoseconds: UInt64 = 60_000_000_000,
        usageStableSessionNanoseconds: UInt64 = 30_000_000_000,
        usageGiveUpNanoseconds: UInt64 = 600_000_000_000
    ) {
        self.discoveryDeadlineNanoseconds = discoveryDeadlineNanoseconds
        self.runnerColdBuildDeadlineNanoseconds = runnerColdBuildDeadlineNanoseconds
        self.artifactVerificationDeadlineNanoseconds = artifactVerificationDeadlineNanoseconds
        self.toolchainProbeDeadlineNanoseconds = toolchainProbeDeadlineNanoseconds
        self.installationDeadlineNanoseconds = installationDeadlineNanoseconds
        self.runnerStartDeadlineNanoseconds = runnerStartDeadlineNanoseconds
        self.connectionDeadlineNanoseconds = connectionDeadlineNanoseconds
        self.handshakeDeadlineNanoseconds = handshakeDeadlineNanoseconds
        self.pingDeadlineNanoseconds = pingDeadlineNanoseconds
        self.cancellationGraceNanoseconds = cancellationGraceNanoseconds
        self.resourceCleanupDeadlineNanoseconds = resourceCleanupDeadlineNanoseconds
        self.retirementDeadlineNanoseconds = retirementDeadlineNanoseconds
        self.idleRetentionNanoseconds = idleRetentionNanoseconds
        self.shutdownOwnerDrainNanoseconds = shutdownOwnerDrainNanoseconds
        self.shutdownSlotTeardownNanoseconds = shutdownSlotTeardownNanoseconds
        self.applicationContextHeartbeatNanoseconds = applicationContextHeartbeatNanoseconds
        self.applicationContextDegradedPollNanoseconds = applicationContextDegradedPollNanoseconds
        self.devicePowerWatchIntervalNanoseconds = devicePowerWatchIntervalNanoseconds
        self.usageReconnectIntervalNanoseconds = usageReconnectIntervalNanoseconds
        self.applicationContextDegradedCeilingNanoseconds = applicationContextDegradedCeilingNanoseconds
        self.usageReconnectCeilingNanoseconds = usageReconnectCeilingNanoseconds
        self.usageStableSessionNanoseconds = usageStableSessionNanoseconds
        self.usageGiveUpNanoseconds = usageGiveUpNanoseconds
    }

    public static let `default` = RuntimePolicy()
}
