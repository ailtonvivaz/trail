import Foundation
import TrailLogging
import TrailRuntime

/// What a restart of the phone's accessibility daemon came to.
public struct IOSDeviceAccessibilityRestartResult: Sendable, Hashable {
    /// Whether the service answered a handshake again within the wait.
    public let recovered: Bool
    /// From the kill to the answer (or to the end of the wait).
    public let elapsedMilliseconds: Int

    public init(recovered: Bool, elapsedMilliseconds: Int) {
        self.recovered = recovered
        self.elapsedMilliseconds = elapsedMilliseconds
    }
}

/// Restarts the iPhone's `axauditd`: a frozen daemon only recovers by being killed, and
/// launchd reopens it. Order: confirmation (nothing runs without it), find the daemon in the process list by its
/// executable name, drop our connection (no goodbye: the daemon is frozen), SIGKILL, then poll the handshake.
struct IOSDeviceAccessibilityServiceRestart: Sendable {
    private static let logger = TrailLogger(.ios, "device-ax-restart")

    static let daemonExecutableName = "axauditd"
    static let pollInterval: Duration = .milliseconds(250)
    static let recoveryTimeout: Duration = .seconds(5)

    static let confirmation = ConfirmationRequest(
        effect: .accessibilityServiceRestart,
        summary: "Kills the iPhone's accessibility daemon (axauditd); the screen reader and Accessibility "
            + "Inspector restart. The screen may be unreadable for a few seconds."
    )

    let services: any IOSDeviceServices
    let remoteAX: IOSDeviceRemoteAXSession
    let clock: any RuntimeClock
    let deviceID: DeviceID
    let confirm: @Sendable (ConfirmationRequest) async throws -> Void
    let generationAlive: @Sendable () -> Bool

    func restart() async throws -> IOSDeviceAccessibilityRestartResult {
        try await confirm(Self.confirmation)
        let processes = try await device { try await services.runningProcesses() }
        let daemons = processes.filter { Self.isDaemon($0.executable) }
        guard daemons.count == 1, let daemon = daemons.first else {
            Self.logger.debug("accessibility daemon not unique in the process list", ["count": .public(daemons.count)])
            throw TrailError(
                code: .capabilityUnavailable,
                message: daemons.isEmpty
                    ? "The iPhone's accessibility daemon is not in its process list."
                    : "The iPhone lists more than one accessibility daemon; Trail does not guess which to kill.",
                retryable: false,
                details: [
                    .init(key: "reason", value: daemons.isEmpty ? "accessibility_daemon_not_found" : "accessibility_daemon_ambiguous"),
                    .init(key: "deviceId", value: deviceID.rawValue),
                ])
        }
        await remoteAX.reset()
        let start = clock.now()
        _ = try await device { try await services.signalProcess(pid: daemon.pid, signal: .kill) }
        let deadline = monotonicDeadline(after: Self.recoveryTimeout, from: start)
        var recovered = false
        while true {
            let beforeSleep = clock.now()
            guard beforeSleep < deadline else { break }
            let untilNextPoll = min(
                Self.pollInterval,
                .nanoseconds(Int64(min(deadline - beforeSleep, UInt64(Int64.max))))
            )
            try await clock.sleep(for: untilNextPoll)
            let afterSleep = clock.now()
            let remainingNanoseconds = deadline > afterSleep ? deadline - afterSleep : 0
            guard remainingNanoseconds > 0 else { break }
            let remaining = Duration.nanoseconds(Int64(min(remainingNanoseconds, UInt64(Int64.max))))
            if await remoteAX.serviceResponds(timeout: remaining) {
                recovered = true
                break
            }
        }
        let elapsed = Int((clock.now() &- start) / 1_000_000)
        Self.logger.debug(
            "accessibility daemon restarted",
            ["recovered": .public(recovered), "elapsedMs": .public(elapsed)])
        return IOSDeviceAccessibilityRestartResult(recovered: recovered, elapsedMilliseconds: elapsed)
    }

    /// Structure only: the last path component of the executable is the daemon's name.
    static func isDaemon(_ executable: String?) -> Bool {
        guard let executable else { return false }
        return executable.split(separator: "/").last.map(String.init) == daemonExecutableName
    }

    private func device<Value: Sendable>(_ body: () async throws -> Value) async throws -> Value {
        do { return try await body() } catch let failure as IOSDeviceServiceFailure {
            Self.logger.debug("accessibility restart device call failed", ["error": .error(failure)])
            throw IOSDeviceFailureContainment.trailError(
                failure, kind: .change, deviceID: deviceID, generationAlive: generationAlive())
        }
    }
}
