import Foundation
import Synchronization
import TrailIOSDevice
import TrailRuntime
import TrailTools

/// The device's logs. Live: `os_trace_relay`, filtered to one pid on the device for an application scope.
/// Backfill: the ring of what Trail has already seen in this Session generation (`IOSDeviceLogRing`), fed by an
/// open follow and by the companion of the application under test; it never asks the device for its archive (33-36 s,
/// ~320 MB), and it says where its coverage starts. The archive is the explicit export
/// (`LogArchiveExportToolProvider`). Entries of apps without a development profile carry `<private>` in place of
/// dynamic values; that is the device's privacy and Trail does not (and cannot) lift it, so a backfill says how many
/// entries were affected.
extension IOSDeviceToolsProvider: LogsToolProvider {
    public func readLogBackfill(
        _ request: LogBackfillRequest,
        for context: ToolSessionContext
    ) async throws -> LogBackfillProviderPayload {
        try Task.checkCancellation()
        try requireIOSDevice(context)

        let deviceID = context.deviceID
        let policy = policy
        let now = now
        // Borrowed even for a device scope: it is where the generation's ring lives. No device call is made for a
        // device scope; an application scope resolves the installed app and any running main pid so closed or
        // crashed apps still return lines already captured in the ring.
        let (ring, target) = try await IOSDeviceToolCall.run(
            context,
            as: (any IOSDeviceLogsConnection).self,
            logsOperation: "log backfill"
        ) { connection in
            let target = try await Self.backfillTarget(request, connection: connection, deviceID: deviceID)
            return (IOSDeviceLogRing.of(connection, policy: policy, now: now), target)
        }
        try Task.checkCancellation()

        let requestedAt = now()
        let since = requestedAt.addingTimeInterval(-TimeInterval(request.lookbackSeconds))
        let read = ring.read(
            since: since,
            processID: target.processID,
            bundlePath: target.bundlePath,
            limit: request.limit
        )
        return Self.addingRedactionDiagnostic(to: Self.backfillPayload(
            read,
            request: request,
            since: since
        ))
    }

    /// The ring's read as the provider payload: what the limits left out is counted as dropped, and a lookback that
    /// reaches before the ring's coverage says so (`ios_device_log_backfill_partial`).
    static func backfillPayload(
        _ read: IOSDeviceLogRing.Read,
        request: LogBackfillRequest,
        since: Date
    ) -> LogBackfillProviderPayload {
        let dropped = read.limitedCount + read.rejectedCount + read.byteLimitedCount
        var diagnostics: [SafeDiagnostic] = []
        if read.coverageStart > since {
            let covered = min(request.lookbackSeconds, max(0, Int(read.readAt.timeIntervalSince(read.coverageStart))))
            diagnostics.append(SafeDiagnostic(
                code: "ios_device_log_backfill_partial",
                message: "Trail has seen this log only from coverageStart on; older lines are in the device archive, "
                    + "which `trail logs export` writes.",
                fields: [
                    .init(key: "coverageStart", value: read.coverageStart.formatted(
                        Date.ISO8601FormatStyle(includingFractionalSeconds: true)
                    )),
                    .init(key: "requestedSeconds", value: String(request.lookbackSeconds)),
                    .init(key: "coveredSeconds", value: String(covered)),
                ]
            ))
        }
        return LogBackfillProviderPayload(
            entries: read.entries,
            truncated: dropped > 0,
            droppedLineCount: dropped,
            diagnostics: diagnostics,
            coverageStart: read.coverageStart
        )
    }

    public func followLogs(
        _ request: LogFollowRequest,
        for context: ToolSessionContext
    ) async throws -> LogFollowProviderSubscription {
        try Task.checkCancellation()
        try requireIOSDevice(context)
        let deviceID = context.deviceID
        let policy = policy
        let now = now
        return try await IOSDeviceToolCall.run(
            context,
            as: (any IOSDeviceLogsConnection).self,
            logsOperation: "log follow"
        ) { connection in
            try await Self.openFollow(
                request,
                connection: connection,
                deviceID: deviceID,
                ring: IOSDeviceLogRing.of(connection, policy: policy, now: now)
            )
        }
    }

    // MARK: Steps (take the connection, not the Session: tested with a fake)

    /// Resolved target of an `IOSDeviceLogRing` backfill read.
    struct BackfillTarget: Sendable, Equatable {
        let processID: UInt32?
        let bundlePath: String?
    }

    /// The pid and bundle path of an application-scoped backfill (the pid is `nil` when the installed app is not
    /// running, so the ring still returns captured lines of its main executable); both are `nil` for the whole
    /// device. Throws `application_not_installed` when the requested app is missing.
    static func backfillTarget(
        _ request: LogBackfillRequest,
        connection: any IOSDeviceLogsConnection,
        deviceID: DeviceID
    ) async throws -> BackfillTarget {
        guard request.scope == .application else { return BackfillTarget(processID: nil, bundlePath: nil) }
        guard let applicationID = request.applicationID else {
            throw TrailError(
                code: .invalidArgument,
                message: "Application-scoped log backfill requires an application identifier.",
                details: [.init(key: "field", value: "applicationId")]
            )
        }
        let resolved = try await resolveApplication(applicationID, connection: connection)
        guard let app = resolved.app else {
            throw applicationNotInstalledError(applicationID, deviceID: deviceID)
        }
        return BackfillTarget(processID: resolved.pid, bundlePath: app.path)
    }

    /// Has the device write its log archive (the tar of a `.logarchive`) to `destination`: the explicit export of
    /// never part of a backfill. Returns the bytes written.
    static func exportArchive(
        connection: any IOSDeviceLogsConnection,
        since: Date,
        destination: URL,
        sizeLimitBytes: UInt64
    ) async throws -> Int {
        let logs = try connection.logServices()
        return try await logs.writeLogArchive(since: since, sizeLimitBytes: sizeLimitBytes, to: destination)
    }

    static func openFollow(
        _ request: LogFollowRequest,
        connection: any IOSDeviceLogsConnection,
        deviceID: DeviceID,
        ring: IOSDeviceLogRing? = nil
    ) async throws -> LogFollowProviderSubscription {
        var processID: UInt32?
        if request.scope == .application, let applicationID = request.applicationID {
            processID = try await resolveProcessID(applicationID, connection: connection, deviceID: deviceID)
        }
        let logs = try connection.logServices()

        let (events, continuation) = AsyncThrowingStream<LogFollowProviderEvent, any Error>.makeStream(
            bufferingPolicy: .bufferingOldest(LogFollowLimits.maximumBufferedEvents)
        )
        let pump = IOSDeviceLogFollowPump(continuation: continuation, deviceID: deviceID, ring: ring)
        // The feed starts before the channel so the ring's coverage never begins after its first line.
        let feed = ring?.begin(pid: processID)
        let channel: any IOSDeviceChannel
        do {
            channel = try await logs.openLogStream(pid: processID) { event in pump.handle(event) }
        } catch {
            if let feed { ring?.end(feed) }
            throw error
        }
        let subscription = IOSDeviceLogFollowSubscription(channel: channel, pump: pump, ring: ring, feed: feed)
        // A consumer that stops reading ends the stream on the device too.
        continuation.onTermination = { _ in
            Task { await subscription.close() }
        }
        return LogFollowProviderSubscription(events: events, close: { await subscription.close() })
    }

    /// The pid of the application's main process, from the device's app and process lists.
    static func resolveProcessID(
        _ applicationID: String,
        connection: any IOSDeviceLogsConnection,
        deviceID: DeviceID
    ) async throws -> UInt32 {
        let resolved = try await resolveApplication(applicationID, connection: connection)
        guard resolved.app != nil else {
            throw applicationNotInstalledError(applicationID, deviceID: deviceID)
        }
        guard let pid = resolved.pid else {
            throw TrailError(
                code: .applicationNotRunning,
                message: "The requested application is not running on the physical iOS device.",
                retryable: true,
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "scope", value: LogBackfillScope.application.rawValue),
                    .init(key: "applicationId", value: applicationID),
                ]
            )
        }
        return pid
    }

    private static func resolveApplication(
        _ applicationID: String,
        connection: any IOSDeviceLogsConnection
    ) async throws -> (app: IOSDeviceInstalledApp?, pid: UInt32?) {
        let services = try connection.deviceServices()
        let apps = try await services.installedApps(includeHidden: true)
        let processes = try await services.runningProcesses()
        return IOSDeviceApplicationProcessResolver.resolveApplication(
            bundleIdentifier: applicationID,
            apps: apps,
            processes: processes
        )
    }

    private static func applicationNotInstalledError(_ applicationID: String, deviceID: DeviceID) -> TrailError {
        TrailError(
            code: .applicationNotInstalled,
            message: "The requested application is not installed on the physical iOS device.",
            details: [
                .init(key: "deviceId", value: deviceID.rawValue),
                .init(key: "applicationId", value: applicationID),
            ]
        )
    }

    /// Adds the note that the device redacted values, when some entries show it.
    static func addingRedactionDiagnostic(to payload: LogBackfillProviderPayload) -> LogBackfillProviderPayload {
        let redacted = payload.entries.filter(IOSDeviceLogRecordMapper.isRedacted).count
        guard redacted > 0 else { return payload }
        let note = SafeDiagnostic(
            code: "ios_device_log_values_redacted",
            message: "The device hides dynamic values of apps that are not signed for development as <private>.",
            fields: [.init(key: "count", value: String(redacted))]
        )
        return LogBackfillProviderPayload(
            entries: payload.entries,
            truncated: payload.truncated,
            droppedLineCount: payload.droppedLineCount,
            diagnostics: payload.diagnostics + [note],
            coverageStart: payload.coverageStart
        )
    }
}

/// Closes a log follow once: the channel on the device first (no event after it returns), then the stream.
private final class IOSDeviceLogFollowSubscription: Sendable {
    private let channel: any IOSDeviceChannel
    private let pump: IOSDeviceLogFollowPump
    private let ring: IOSDeviceLogRing?
    private let feed: IOSDeviceLogRing.Feed?
    private let closed = Mutex(false)

    init(
        channel: any IOSDeviceChannel,
        pump: IOSDeviceLogFollowPump,
        ring: IOSDeviceLogRing?,
        feed: IOSDeviceLogRing.Feed?
    ) {
        self.channel = channel
        self.pump = pump
        self.ring = ring
        self.feed = feed
    }

    func close() async {
        guard closed.withLock({ state in
            defer { state = true }
            return !state
        }) else { return }
        do {
            try await channel.close()
        } catch {
            IOSDeviceToolsLog.logs.debug(
                "the device log channel did not close cleanly",
                ["error.type": .type(of: error), "error": .error(error)]
            )
        }
        pump.finish()
        // After the channel closed no line arrives: the ring stops counting this scope as seen.
        if let feed { ring?.end(feed) }
    }
}
