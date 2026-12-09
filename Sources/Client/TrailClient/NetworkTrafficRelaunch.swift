import Foundation

/// Relaunching an app so a proxy traffic attaches to it, then waiting until the traffic intercepts.
/// One algorithm for every client: the CLI's `trail network traffic start --relaunch`, the MCP's
/// `set_network_traffic` with `relaunch: true`, and the Desktop's "Relaunch and attach".
public enum NetworkTrafficRelaunch {
    /// How long the relaunched application has to attach.
    public static let defaultTimeout: Duration = .seconds(10)

    /// Relaunches through `relaunch`, then follows `readings` (the daemon's `networkTraffic`
    /// observation: the daemon reads, the client only listens) until the traffic of
    /// `applicationID` is intercepting and not refuted by verification. Fails when the traffic
    /// ends, moves to another application, or does not intercept within `timeout`; then one
    /// finite read through `state` decides.
    public static func run(
        applicationID: String,
        relaunch: () async throws -> Void,
        readings: @escaping @Sendable () -> AsyncThrowingStream<NetworkTrafficState, any Error>,
        state: () async throws -> NetworkTrafficState,
        timeout: Duration = defaultTimeout,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws -> NetworkTrafficState {
        // Listening before the relaunch: an attachment that lands during it is not missed.
        let observed = readings()
        try await relaunch()
        let followed: NetworkTrafficState? = try await withThrowingTaskGroup(of: NetworkTrafficState?.self) { group in
            group.addTask {
                for try await current in observed {
                    if try decide(current, applicationID: applicationID) { return current }
                }
                return nil
            }
            group.addTask {
                try await sleep(timeout)
                return nil
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
        try Task.checkCancellation()
        if let followed { return followed }
        let last = try await state()
        if try decide(last, applicationID: applicationID) { return last }
        throw TrailClientError(
            code: .timeout,
            message: "The relaunched application did not attach to the Network traffic.",
            retryable: true,
            details: [TrailErrorDetail(key: "lifecycle", value: last.lifecycle.rawValue)]
                + (last.reason.map { [TrailErrorDetail(key: "reason", value: $0)] } ?? [])
        )
    }

    /// True when `current` is the attached traffic; throws when it can no longer become one.
    private static func decide(_ current: NetworkTrafficState, applicationID: String) throws -> Bool {
        if let owner = current.applicationID, owner != applicationID {
            throw TrailClientError(
                code: .applicationContextChanged,
                message: "The Network traffic now belongs to another application.",
                details: [
                    TrailErrorDetail(key: "expectedApplicationId", value: applicationID),
                    TrailErrorDetail(key: "applicationId", value: owner),
                ]
            )
        }
        switch current.lifecycle {
        case .intercepting where current.verified != false:
            return true
        case .off, .stopping, .failed:
            throw TrailClientError(
                code: .capabilityUnavailable,
                message: "The Network traffic ended while the application relaunched.",
                details: [TrailErrorDetail(key: "lifecycle", value: current.lifecycle.rawValue)]
                    + (current.reason.map { [TrailErrorDetail(key: "reason", value: $0)] } ?? [])
            )
        case .intercepting, .starting, .reattachRequired:
            return false
        }
    }
}

extension TrailClient {
    /// Relaunches the application so the device's traffic attaches to it, then returns the traffic
    /// once it intercepts. See `NetworkTrafficRelaunch`.
    public func relaunchForNetworkTraffic(
        deviceID: String,
        applicationID: String
    ) async throws -> NetworkTrafficState {
        try await NetworkTrafficRelaunch.run(
            applicationID: applicationID,
            relaunch: {
                _ = try await self.launchApplication(
                    deviceID: deviceID,
                    applicationID: applicationID,
                    options: ApplicationLaunchOptions(relaunch: true)
                )
            },
            readings: { self.networkTrafficReadings(deviceID: deviceID) },
            state: { try await self.networkTrafficState(deviceID: deviceID) }
        )
    }

    /// The available readings of the device's `networkTraffic` observation; unavailable readings,
    /// reconnects and the like are skipped (the caller's deadline bounds the wait).
    func networkTrafficReadings(deviceID: String) -> AsyncThrowingStream<NetworkTrafficState, any Error> {
        let observed = observe(.networkTraffic(deviceID: deviceID))
        return AsyncThrowingStream { continuation in
            let relay = Task {
                do {
                    for try await element in observed {
                        if case let .value(.available(state), _) = element { continuation.yield(state) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in relay.cancel() }
        }
    }

    /// Starts the traffic and, with `relaunch`, relaunches the application when the traffic needs
    /// it to attach (`reattach-required`), returning the intercepting traffic.
    public func startNetworkTraffic(
        deviceID: String,
        applicationID: String,
        trafficID: String? = nil,
        relaunch: Bool
    ) async throws -> NetworkTrafficState {
        let started = try await startNetworkTraffic(
            deviceID: deviceID,
            applicationID: applicationID,
            trafficID: trafficID
        )
        guard relaunch, started.lifecycle == .reattachRequired else { return started }
        return try await relaunchForNetworkTraffic(deviceID: deviceID, applicationID: applicationID)
    }
}
