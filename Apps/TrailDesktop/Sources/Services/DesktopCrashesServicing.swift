import Foundation
import TrailClient

/// The crash collection the daemon keeps, the same one `trail crash` and the MCP
/// `trail_crashes` read. New and changed crashes arrive on their own flow (`observeCrashes`), never
/// by polling.
protocol DesktopCrashesServicing: Sendable {
    func crashes(deviceID: String, applicationID: String) async throws -> [CrashSummary]
    /// The full crash; `wait` lets a provisional one wait (≤ 30 s) for its system report.
    func crash(_ crashID: String, wait: Duration?) async throws -> CrashReadResult
    func exportCrash(_ crashID: String, directory: String) async throws -> CrashExportResult
    /// Deletes these crashes (the same as `trail crash clear <ids>`); returns the ids deleted.
    func deleteCrashes(_ crashIDs: [String]) async throws -> [String]
    /// Every crash of a watched device as it is created or changes, in order and never coalesced.
    /// A `.gap` means some were lost: reload the lists.
    func observeCrashes() async -> AsyncThrowingStream<DesktopObserved<CrashChange>, any Error>
}

extension DesktopCrashesServicing {
    func crashes(deviceID: String, applicationID: String) async throws -> [CrashSummary] {
        throw Self.crashesUnavailable
    }

    func crash(_ crashID: String, wait: Duration?) async throws -> CrashReadResult {
        throw Self.crashesUnavailable
    }

    func exportCrash(_ crashID: String, directory: String) async throws -> CrashExportResult {
        throw Self.crashesUnavailable
    }

    func deleteCrashes(_ crashIDs: [String]) async throws -> [String] {
        throw Self.crashesUnavailable
    }

    /// Services without the observation channel see no live crash.
    func observeCrashes() async -> AsyncThrowingStream<DesktopObserved<CrashChange>, any Error> {
        AsyncThrowingStream { $0.finish() }
    }

    private static var crashesUnavailable: TrailClientError {
        TrailClientError(code: .capabilityUnavailable, message: "This service has no crash collection.")
    }
}

extension TrailDesktopService: DesktopCrashesServicing {
    /// Every crash of the app on the device, newest first (the collection's own limit applies).
    static let crashListLimit = 1_000

    func crashes(deviceID: String, applicationID: String) async throws -> [CrashSummary] {
        try await client.listCrashes(CrashListQuery(
            deviceID: deviceID,
            applicationID: applicationID,
            limit: Self.crashListLimit
        )).crashes
    }

    func crash(_ crashID: String, wait: Duration?) async throws -> CrashReadResult {
        try await client.readCrash(crashID, detail: .full, wait: wait)
    }

    func exportCrash(_ crashID: String, directory: String) async throws -> CrashExportResult {
        try await client.exportCrash(crashID, directory: directory)
    }

    func deleteCrashes(_ crashIDs: [String]) async throws -> [String] {
        try await client.deleteCrashes(.ids(crashIDs)).deleted
    }

    func observeCrashes() async -> AsyncThrowingStream<DesktopObserved<CrashChange>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<CrashChange>.crashes),
            topic: "crashes"
        ) { $0 }
    }
}
