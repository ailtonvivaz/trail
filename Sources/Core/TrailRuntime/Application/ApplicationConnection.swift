import Foundation

public protocol ApplicationConnection: DeviceSessionConnection {
    func listInstalledApplications() async throws -> [InstalledApplication]
    func applicationIcon(_ applicationID: String) async throws -> ApplicationIcon
    /// Returns the installed application's identifier when the platform can read it from the
    /// artifact; nil when it cannot.
    func installApplication(at bundleURL: URL) async throws -> String?
    func uninstallApplication(_ applicationID: String) async throws
    func launchApplication(_ applicationID: String, options: ApplicationLaunchOptions) async throws
    func activateApplication(_ applicationID: String) async throws
    func terminateApplication(_ applicationID: String) async throws
    func resetApplication(_ applicationID: String) async throws
    /// Reads one app's details; the data size only when `includeDataSize` (it walks the data).
    func applicationDetails(_ applicationID: String, includeDataSize: Bool) async throws -> ApplicationDetails
    /// Quits the app and erases its data; it stays installed and is not opened.
    func clearApplicationData(_ applicationID: String) async throws
    /// Copies the installed app into `directory` on this Mac and returns the files written.
    func exportApplication(_ applicationID: String, to directory: URL) async throws -> [URL]
    func openApplicationURL(_ url: URL) async throws
    /// Whether the app is installed, listed or not: iOS leaves system apps off the home screen
    /// out of the list, and they stay selectable.
    func isApplicationInstalled(_ applicationID: String) async throws -> Bool
}

public extension ApplicationConnection {
    func isApplicationInstalled(_ applicationID: String) async throws -> Bool {
        try await listInstalledApplications().contains { $0.applicationID == applicationID }
    }
}
