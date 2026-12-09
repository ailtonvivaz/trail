import Foundation
import TrailLogging
import TrailRuntime

/// The one remote-AX connection of a Session's generation: opened lazily on first use,
/// kept while the Session lives, closed with `clientNeedsAccessibility: NO` at the end. A dropped
/// generation takes the connection with it; the next lease opens a new one.
///
/// A request that times out poisons the client (answers have no id). The session then opens a fresh connection:
/// if it answers `deviceAPIVersion` within `probeTimeout` the first one was a one-off and the read is tried once
/// more; if the fresh one is silent too, the phone's `axauditd` is stuck and the error says so, with the
/// restart action available.
actor IOSDeviceRemoteAXSession {
    private static let logger = TrailLogger(.ios, "device-ax-session")

    static let defaultRequestTimeout: Duration = .seconds(3)
    static let defaultProbeTimeout: Duration = .seconds(2)

    private let opener: any IOSDeviceRemoteAXOpening
    private let deviceID: DeviceID
    private let generationAlive: @Sendable () -> Bool
    private let requestTimeout: Duration
    private let probeTimeout: Duration
    private var client: RemoteAXClient?
    private var closed = false
    /// The last probe failure that was logged, so a phone that stays unresponsive logs once, not per probe.
    private var lastProbeFailure: String?

    init(
        opener: any IOSDeviceRemoteAXOpening,
        deviceID: DeviceID,
        generationAlive: @escaping @Sendable () -> Bool = { true },
        requestTimeout: Duration = defaultRequestTimeout,
        probeTimeout: Duration = defaultProbeTimeout
    ) {
        self.opener = opener
        self.deviceID = deviceID
        self.generationAlive = generationAlive
        self.requestTimeout = requestTimeout
        self.probeTimeout = probeTimeout
    }

    /// Runs `body` with a reader over the live connection, recovering once from a dead one (see the type).
    func withReader<Value: Sendable>(
        _ body: @Sendable (IOSDeviceAccessibilityReader) async throws -> Value
    ) async throws -> Value {
        guard !closed else { throw sessionClosed() }
        do {
            let live = try await liveClient(handshakeTimeout: RemoteAXClient.handshakeTimeout)
            return try await body(IOSDeviceAccessibilityReader(requester: live))
        } catch {
            guard Self.isLinkFailure(error) else { throw translate(error) }
            Self.logger.debug("remote AX connection failed; probing with a new one")
        }
        await discardClient()
        guard generationAlive() else { throw TrailError.deviceDisconnected(deviceID: deviceID) }
        do {
            let fresh = try await liveClient(handshakeTimeout: probeTimeout)
            return try await body(IOSDeviceAccessibilityReader(requester: fresh))
        } catch {
            await discardClient()
            throw translate(error, afterRetry: true)
        }
    }

    /// Whether the service answers a handshake now: the probe of `accessibility_service_unresponsive`.
    func serviceResponds(timeout: Duration? = nil) async -> Bool {
        guard !closed else { return false }
        let handshakeTimeout = min(timeout ?? probeTimeout, probeTimeout)
        guard handshakeTimeout > .zero else { return false }
        do {
            _ = try await liveClient(handshakeTimeout: handshakeTimeout)
            lastProbeFailure = nil
            return true
        } catch {
            let failure = String(describing: error)
            if failure != lastProbeFailure {
                lastProbeFailure = failure
                Self.logger.debug(
                    "remote AX service did not answer the probe",
                    ["error.type": .type(of: error), "error": .error(error)]
                )
            }
            return false
        }
    }

    /// Drops the connection without the goodbye (`clientNeedsAccessibility: NO`): the daemon behind it is frozen or
    /// about to be killed (restart), so there is nobody to tell. The next use opens a new one.
    func reset() async {
        let old = client
        client = nil
        await old?.close(notify: false)
    }

    /// Closes the connection, telling the phone this client is gone. Idempotent.
    func shutdown() async {
        closed = true
        await client?.close()
        client = nil
    }

    // MARK: Connection

    private func liveClient(handshakeTimeout: Duration) async throws -> RemoteAXClient {
        if let client, await client.isUsable { return client }
        client = nil
        let started = ContinuousClock.now
        let transport = try await opener.openRemoteAX(timeout: handshakeTimeout)
        let remaining = handshakeTimeout - started.duration(to: ContinuousClock.now)
        guard remaining > .zero else {
            await transport.close()
            throw RemoteAXError.handshakeFailed("The remote AX channel used the full handshake budget while opening.")
        }
        let opened = try await RemoteAXClient.open(transport: transport, requestTimeout: requestTimeout, handshakeTimeout: remaining)
        if closed {
            await opened.close()
            throw sessionClosed()
        }
        client = opened
        return opened
    }

    private func discardClient() async {
        let old = client
        client = nil
        await old?.close()
    }

    // MARK: Errors

    private static func isLinkFailure(_ error: Error) -> Bool {
        switch error {
        case is RemoteAXError: true
        case let failure as IOSDeviceByteTransportFailure:
            if case .serviceUnavailable = failure { false } else { true }
        default: false
        }
    }

    private func translate(_ error: Error, afterRetry: Bool = false) -> Error {
        switch error {
        case let failure as IOSDeviceByteTransportFailure:
            if case .serviceUnavailable = failure {
                return TrailError(
                    code: .capabilityUnavailable,
                    message: "The iPhone does not offer its accessibility service. Mount the developer disk "
                        + "image (Developer Mode on, device trusted), then retry.",
                    retryable: false,
                    details: [
                        .init(key: "reason", value: PhysicalDeviceDiagnostic.developerDiskImageMissing.rawValue),
                        .init(key: "deviceId", value: deviceID.rawValue),
                    ])
            }
            return unresponsive()
        case is RemoteAXError:
            guard generationAlive() else { return TrailError.deviceDisconnected(deviceID: deviceID) }
            return unresponsive()
        case let trail as TrailError:
            return trail
        default:
            return error
        }
    }

    private func unresponsive() -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "The iPhone's accessibility service stopped answering. Restart it "
                + "(trail accessibility restart-service) and retry.",
            retryable: true,
            details: [
                .init(
                    key: "reason", value: PhysicalDeviceDiagnostic.accessibilityServiceUnresponsive.rawValue),
                .init(key: "deviceId", value: deviceID.rawValue),
            ])
    }

    private func sessionClosed() -> TrailError {
        TrailError(
            code: .deviceNotReady,
            message: "The physical device session is closed.",
            retryable: true,
            details: [
                .init(key: "deviceId", value: deviceID.rawValue),
                .init(key: "reason", value: "session_closed"),
            ])
    }
}
