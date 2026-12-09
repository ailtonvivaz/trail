import TrailRuntime

package typealias AndroidRunnerTeardown = @Sendable () async -> SessionTeardownReport
/// Re-proves absence after an inconclusive teardown; `guestSerial` is another adb route of the
/// same-boot device to run the guest commands over when the generation's own serial is gone.
package typealias AndroidRunnerRecovery = @Sendable (_ guestSerial: String?) async -> SessionTeardownReport

/// Owns exactly one Runner generation per Android device and serializes adapter shutdown.
package actor AndroidRunnerGenerationState {
    /// How messages name the adapter's devices ("Android Emulator", "Android device").
    private let deviceKind: String

    package init(deviceKind: String) {
        self.deviceKind = deviceKind
    }

    private struct Reservation: Sendable {
        let token: GenerationToken
        var connection: (any DeviceSessionConnection)?
        var teardown: AndroidRunnerTeardown?
        var recovery: AndroidRunnerRecovery?
    }

    private var reservations: [DeviceID: Reservation] = [:]
    private var isShuttingDown = false

    package func reserve(_ token: GenerationToken) throws {
        guard !isShuttingDown else {
            throw TrailError(
                code: .runnerUnavailable,
                message: "The \(deviceKind) adapter is shutting down."
            )
        }
        guard reservations[token.deviceID] == nil else {
            throw TrailError(
                code: .runnerUnavailable,
                message: "A Runner generation is already reserved for this \(deviceKind).",
                details: [.init(key: "deviceId", value: token.deviceID.rawValue)]
            )
        }
        reservations[token.deviceID] = Reservation(
            token: token,
            connection: nil,
            teardown: nil,
            recovery: nil
        )
    }

    package func attachTeardown(
        _ teardown: @escaping AndroidRunnerTeardown,
        recovery: @escaping AndroidRunnerRecovery,
        for token: GenerationToken
    ) -> Bool {
        guard var reservation = reservations[token.deviceID], reservation.token == token else {
            return false
        }
        reservation.teardown = teardown
        reservation.recovery = recovery
        reservations[token.deviceID] = reservation
        return true
    }

    package func publish(
        _ connection: any DeviceSessionConnection,
        for token: GenerationToken
    ) -> Bool {
        guard var reservation = reservations[token.deviceID], reservation.token == token else {
            return false
        }
        reservation.connection = connection
        reservations[token.deviceID] = reservation
        return true
    }

    package func release(_ token: GenerationToken) {
        guard reservations[token.deviceID]?.token == token else { return }
        reservations.removeValue(forKey: token.deviceID)
    }

    package func clear(deviceID: DeviceID) {
        reservations.removeValue(forKey: deviceID)
    }

    package func recoveryAction(for deviceID: DeviceID) -> AndroidRunnerRecovery? {
        guard let reservation = reservations[deviceID] else { return nil }
        if let recovery = reservation.recovery { return recovery }
        guard let teardown = reservation.teardown else { return nil }
        return { _ in await teardown() }
    }

    /// The reserved generation's token (its boot identity says which boot a recovery may ride).
    package func token(for deviceID: DeviceID) -> GenerationToken? {
        reservations[deviceID]?.token
    }

    package func beginShutdown() -> [AndroidRunnerTeardown] {
        isShuttingDown = true
        return reservations.values.compactMap { reservation in
            if let connection = reservation.connection {
                return { await connection.shutdown() }
            }
            return reservation.teardown
        }
    }

    package func finishShutdown() {
        reservations.removeAll()
    }
}
