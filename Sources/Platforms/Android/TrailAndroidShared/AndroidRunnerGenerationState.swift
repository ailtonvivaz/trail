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
        /// The generation was torn down and could not prove its Runner gone: it no longer serves a Session.
        var teardownUnproven = false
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
            recovery: nil,
            teardownUnproven: false
        )
    }

    /// Reserves the device's Runner generation for `token`, first recovering what an earlier generation left
    /// reserved. A generation whose teardown could not prove its Runner gone keeps its reservation; once the
    /// Runtime has closed its Session (the device changed owner or state while it was quarantined), nothing
    /// would ever recover it, and every later Session would be refused until the daemon restarts. The
    /// leftover's own recovery runs here, over `guestSerial` (the device's current adb route), and the
    /// reservation is replaced only when that proves the old Runner absent. A generation that was never torn
    /// down still serves its Session and keeps refusing. The Runtime opens a new Session on a device only
    /// once the slot that held the old generation is gone (a quarantined Session admits no new one), so no
    /// later recovery for the replaced generation can reach the new reservation.
    package func reserve(_ token: GenerationToken, recoveringOverSerial guestSerial: String?) async throws {
        if let existing = reservations[token.deviceID], existing.token != token, existing.teardownUnproven,
           let recovery = recoveryAction(for: token.deviceID)
        {
            let leftover = existing.token
            let report = await recovery(guestSerial)
            AndroidLog.runner.debug(
                "android_runner_leftover_reservation_recovered absenceProven=\(report.resourceAbsenceProven, privacy: .public) failures=\(report.failures.count, privacy: .public)"
            )
            if report.resourceAbsenceProven, reservations[token.deviceID]?.token == leftover {
                reservations.removeValue(forKey: token.deviceID)
            }
        }
        try reserve(token)
    }

    /// Records that `token`'s teardown ran and could not prove its Runner gone.
    package func markTeardownUnproven(_ token: GenerationToken) {
        guard var reservation = reservations[token.deviceID], reservation.token == token else { return }
        reservation.teardownUnproven = true
        reservations[token.deviceID] = reservation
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
