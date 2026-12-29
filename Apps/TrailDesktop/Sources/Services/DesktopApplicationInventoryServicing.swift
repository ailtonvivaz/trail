import Foundation
import TrailClient

/// What the Apps tab reads and does beyond the app list, the same calls as
/// `trail app info|export|clear-data` and the MCP `trail_app_info info`, `trail_app_export` and
/// `trail_app_erase clear_data`.
protocol DesktopApplicationInventoryServicing: Sendable {
    /// One app's details; the data size only when asked for (it walks every file).
    func applicationDetails(
        deviceID: String,
        applicationID: String,
        includeDataSize: Bool
    ) async throws -> DesktopApplicationDetails
    /// Copies the installed app into `directory`; returns the files written.
    func exportApplication(deviceID: String, applicationID: String, directory: URL) async throws -> [URL]
    /// Quits the app and erases its data; it stays installed and closed.
    func clearApplicationData(deviceID: String, applicationID: String) async throws -> DesktopApplicationReceipt
}

extension DesktopApplicationInventoryServicing {
    func applicationDetails(
        deviceID: String,
        applicationID: String,
        includeDataSize: Bool
    ) async throws -> DesktopApplicationDetails {
        throw Self.inventoryUnavailable
    }

    func exportApplication(deviceID: String, applicationID: String, directory: URL) async throws -> [URL] {
        throw Self.inventoryUnavailable
    }

    func clearApplicationData(deviceID: String, applicationID: String) async throws -> DesktopApplicationReceipt {
        throw Self.inventoryUnavailable
    }

    private static var inventoryUnavailable: TrailClientError {
        TrailClientError(code: .capabilityUnavailable, message: "This service has no app inventory.")
    }
}

extension TrailDesktopService: DesktopApplicationInventoryServicing {
    func applicationDetails(
        deviceID: String,
        applicationID: String,
        includeDataSize: Bool
    ) async throws -> DesktopApplicationDetails {
        let details = try await client.applicationDetails(
            deviceID: deviceID,
            applicationID: applicationID,
            includeDataSize: includeDataSize
        )
        return DesktopApplicationDetails(
            installedAt: details.installedAt,
            updatedAt: details.updatedAt,
            minimumOSVersion: details.minimumOSVersion,
            targetSDKVersion: details.targetSDKVersion,
            compileSDKVersion: details.compileSDKVersion,
            xcodeVersion: details.xcodeVersion,
            xcodeBuild: details.xcodeBuild,
            buildType: details.buildType.map {
                switch $0 {
                case .debug: .debug
                case .profile: .profile
                case .release: .release
                }
            },
            pushUnavailableReason: details.pushUnavailableReason,
            urlSchemes: details.urlSchemes,
            linkDomains: details.linkDomains,
            bundleSizeBytes: details.bundleSizeBytes,
            dataSizeBytes: details.dataSizeBytes,
            dataContainerURL: details.dataContainerPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
        )
    }

    func exportApplication(deviceID: String, applicationID: String, directory: URL) async throws -> [URL] {
        try await client.exportApplication(
            deviceID: deviceID,
            applicationID: applicationID,
            destination: directory
        ).files.map { URL(fileURLWithPath: $0) }
    }

    func clearApplicationData(deviceID: String, applicationID: String) async throws -> DesktopApplicationReceipt {
        Self.receipt(try await client.clearApplicationData(deviceID: deviceID, applicationID: applicationID))
    }
}
