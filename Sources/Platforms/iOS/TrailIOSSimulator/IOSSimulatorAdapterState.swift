import TrailRuntime

actor IOSSimulatorAdapterState {
    struct Reservation: Sendable {
        let token: GenerationToken
        var connection: (any DeviceSessionConnection)?
    }

    private var reservations: [DeviceID: Reservation] = [:]
    private var isShuttingDown = false

    func reserve(_ token: GenerationToken) throws {
        guard !isShuttingDown else {
            throw TrailError(
                code: .runnerUnavailable,
                message: "The iOS Simulator adapter is shutting down."
            )
        }
        guard reservations[token.deviceID] == nil else {
            throw TrailError(
                code: .runnerUnavailable,
                message: "A Session generation is already reserved for this Simulator.",
                details: [.init(key: "deviceId", value: token.deviceID.rawValue)]
            )
        }
        reservations[token.deviceID] = Reservation(token: token, connection: nil)
    }

    func publish(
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

    func release(_ token: GenerationToken) {
        guard reservations[token.deviceID]?.token == token else { return }
        reservations.removeValue(forKey: token.deviceID)
    }

    func clear(deviceID: DeviceID) {
        reservations.removeValue(forKey: deviceID)
    }

    func beginShutdown() -> [@Sendable () async -> SessionTeardownReport] {
        isShuttingDown = true
        return reservations.values.compactMap { reservation in
            guard let connection = reservation.connection else { return nil }
            return { await connection.shutdown() }
        }
    }

    func finishShutdown() {
        reservations.removeAll()
    }
}
