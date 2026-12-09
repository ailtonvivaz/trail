import Foundation
import TrailRuntime

/// Pure mapping between the device tools' types and the Runtime's application models.
enum IOSDeviceApplicationMapper {
    static func installedApplication(_ app: IOSDeviceInstalledApp) throws -> InstalledApplication {
        try InstalledApplication(
            applicationID: app.bundleIdentifier,
            name: app.name,
            isSystem: app.isFirstParty,
            bundlePath: app.path,
            version: app.version,
            build: app.bundleVersion
        )
    }

    static func details(
        _ details: IOSDeviceAppDetails,
        installed: InstalledApplication,
        includeDataSize: Bool
    ) -> ApplicationDetails {
        ApplicationDetails(
            application: installed,
            minimumOSVersion: details.minimumOSVersion,
            targetSDKVersion: details.platformVersion,
            xcodeVersion: details.xcodeVersion,
            xcodeBuild: details.xcodeBuild,
            // iOS cannot tell a profile build from release; `get-task-allow` is what makes a build debuggable.
            buildType: details.getTaskAllow.map { $0 ? .debug : .release },
            urlSchemes: details.urlSchemes,
            linkDomains: details.linkDomains,
            bundleSizeBytes: details.staticDiskUsage,
            dataSizeBytes: includeDataSize ? details.dynamicDiskUsage : nil,
            dataAccess: dataAccess(details),
            distribution: distribution(details)
        )
    }

    /// `full` for a development-signed app (`get-task-allow`: the file service opens its container), `documents`
    /// when it shares files (`UIFileSharingEnabled`, `LSSupportsOpeningDocumentsInPlace`: house arrest's
    /// `/Documents`), `none` otherwise.
    static func dataAccess(_ details: IOSDeviceAppDetails) -> ApplicationDataAccess {
        if details.getTaskAllow == true { return .full }
        if details.fileSharingEnabled == true || details.supportsOpeningDocumentsInPlace == true { return .documents }
        return .none
    }

    /// What the installed app's own metadata proves. An ad hoc or enterprise build cannot be told from a store one
    /// by what the device lists, so a signer that is not Apple's store signing identity stays `unknown`.
    static func distribution(_ details: IOSDeviceAppDetails) -> ApplicationDistribution {
        if details.applicationType == "System" { return .system }
        if details.getTaskAllow == true { return .development }
        if details.betaReportsActive == true { return .store }
        if details.signerIdentity == "Apple iPhone OS Application Signing" { return .store }
        return .unknown
    }

    /// Whether process `executable` (the device's path or `file://` URL of the binary) lives in the app bundle at
    /// `bundlePath`. The device spells the same container as `/private/var/...` and `/var/...`.
    static func isProcess(executable: String?, inBundleAt bundlePath: String) -> Bool {
        guard let executable else { return false }
        let process = normalized(executable)
        let bundle = normalized(bundlePath)
        guard !bundle.isEmpty else { return false }
        return process == bundle || process.hasPrefix(bundle + "/")
    }

    private static func normalized(_ path: String) -> String {
        var value = path
        if value.hasPrefix("file://") {
            value = String(value.dropFirst("file://".count))
            value = value.removingPercentEncoding ?? value
        }
        if value.hasPrefix("/private/") { value = String(value.dropFirst("/private".count)) }
        while value.count > 1, value.hasSuffix("/") { value.removeLast() }
        return value
    }
}
