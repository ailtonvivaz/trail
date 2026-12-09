import Foundation
import OSLog
import TrailClient

/// The system services of an iOS Simulator, as the Info inspector reads and changes them. The
/// same daemon calls back the CLI and the MCP, so the three cannot drift.
protocol DesktopSimulatorServicesServicing: Sendable {
    func simulatorServicesCatalog() async throws -> TrailSimulatorProfileCatalog

    /// One device's services, and what `applicationID`'s bundle declares when one is named.
    func simulatorServices(deviceID: String, applicationID: String?) async throws -> TrailSimulatorProfile

    /// The device's services as the daemon follows them (`simulatorServices` observation topic),
    /// without an app's declarations. A failed reading is a `.failure` element, not the end.
    func observeSimulatorServices(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<TrailSimulatorProfile, any Error>>, any Error>

    func changeSimulatorServices(
        _ change: TrailSimulatorProfileChange,
        deviceID: String
    ) async throws -> TrailSimulatorProfile
}

extension DesktopSimulatorServicesServicing {
    /// Finite fallback for services without the observation channel: one reading, then the end.
    /// Never add a timer here: the daemon owns the cadence.
    func observeSimulatorServices(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<TrailSimulatorProfile, any Error>>, any Error> {
        let service = self
        return AsyncThrowingStream { continuation in
            let read = Task {
                do {
                    let profile = try await service.simulatorServices(deviceID: deviceID, applicationID: nil)
                    continuation.yield(.value(.success(profile)))
                } catch is CancellationError {
                    DesktopLog.tools.debug("Finite simulator services read cancelled")
                } catch {
                    DesktopLog.tools.debug(
                        "Finite simulator services read failed code=\(error: error)"
                    )
                    continuation.yield(.value(.failure(error)))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in read.cancel() }
        }
    }
}

extension TrailDesktopService: DesktopSimulatorServicesServicing {
    func simulatorServicesCatalog() async throws -> TrailSimulatorProfileCatalog {
        try await client.simulatorProfileCatalog()
    }

    func simulatorServices(deviceID: String, applicationID: String?) async throws -> TrailSimulatorProfile {
        try await client.simulatorProfile(deviceID: deviceID, bundleID: applicationID)
    }

    func observeSimulatorServices(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<TrailSimulatorProfile, any Error>>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<TrailObservedReading<TrailSimulatorProfile>>.simulatorServices(
                deviceID: deviceID
            )),
            topic: "simulatorServices"
        ) { reading in
            reading.desktopToolResult { $0 }
        }
    }

    func changeSimulatorServices(
        _ change: TrailSimulatorProfileChange,
        deviceID: String
    ) async throws -> TrailSimulatorProfile {
        try await client.changeSimulatorProfile(change, deviceID: deviceID)
    }
}
