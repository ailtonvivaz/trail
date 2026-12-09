import Foundation
import TrailClient

/// Language, region, time zone and time of a device, as the Info inspector reads and changes them.
/// The same daemon calls back the CLI and the MCP, so the three cannot
/// drift; the effect of a change comes from the daemon's preview, never computed here.
protocol DesktopRegionalServicing: Sendable {
    func regionalSettings(deviceID: String) async throws -> RegionalSettingsResult

    /// What applying `changes` would do, nothing changed.
    func previewRegionalChanges(deviceID: String, changes: RegionalChanges) async throws -> RegionalChangeResult

    func applyRegionalChanges(
        deviceID: String,
        changes: RegionalChanges,
        relaunchArguments: [String]
    ) async throws -> RegionalChangeResult

    /// The device's regional settings the daemon pushes (`regional` topic): the current reading,
    /// then every change made through Trail, by anyone. A failed reading is a value, not the end.
    func observeRegional(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<RegionalSettingsResult, any Error>>, any Error>
}

extension DesktopRegionalServicing {
    /// Services without the observation channel: one reading, then the end. Never a timer.
    func observeRegional(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<RegionalSettingsResult, any Error>>, any Error> {
        let service = self
        return AsyncThrowingStream { continuation in
            let read = Task {
                do {
                    continuation.yield(.value(.success(try await service.regionalSettings(deviceID: deviceID))))
                } catch {
                    continuation.yield(.value(.failure(error)))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in read.cancel() }
        }
    }

    /// Doubles that never exercise regional settings inherit the refusal.
    func regionalSettings(deviceID _: String) async throws -> RegionalSettingsResult {
        throw TrailClientError(code: .capabilityUnavailable, message: "Language, region and time are unavailable.")
    }

    func previewRegionalChanges(deviceID _: String, changes _: RegionalChanges) async throws -> RegionalChangeResult {
        throw TrailClientError(code: .capabilityUnavailable, message: "Language, region and time are unavailable.")
    }

    func applyRegionalChanges(
        deviceID _: String,
        changes _: RegionalChanges,
        relaunchArguments _: [String]
    ) async throws -> RegionalChangeResult {
        throw TrailClientError(code: .capabilityUnavailable, message: "Language, region and time are unavailable.")
    }
}

extension TrailDesktopService: DesktopRegionalServicing {
    func observeRegional(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<RegionalSettingsResult, any Error>>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<TrailObservedReading<RegionalSettingsResult>>.regional(deviceID: deviceID)),
            topic: "regional"
        ) { (reading: TrailObservedReading<RegionalSettingsResult>) -> Result<RegionalSettingsResult, any Error> in
            switch reading {
            case let .available(result): .success(result)
            case let .unavailable(error): .failure(error)
            }
        }
    }

    func regionalSettings(deviceID: String) async throws -> RegionalSettingsResult {
        try await client.regionalSettings(deviceID: deviceID)
    }

    func previewRegionalChanges(deviceID: String, changes: RegionalChanges) async throws -> RegionalChangeResult {
        try await client.previewRegionalChanges(deviceID: deviceID, changes: changes)
    }

    func applyRegionalChanges(
        deviceID: String,
        changes: RegionalChanges,
        relaunchArguments: [String]
    ) async throws -> RegionalChangeResult {
        try await client.applyRegionalChanges(
            deviceID: deviceID,
            changes: changes,
            relaunchArguments: relaunchArguments
        )
    }
}
