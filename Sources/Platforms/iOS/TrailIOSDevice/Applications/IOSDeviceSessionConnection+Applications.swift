import Foundation
import TrailRuntime

/// The application operations of a physical iPhone. Every method admits the call (the Session is
/// open; launch and activate also need the device unlocked, which Trail never does itself) and delegates to
/// `IOSDeviceApplicationProvider`, where the rules (the safety rules, the install precheck) live.
extension IOSDeviceSessionConnection: ApplicationConnection {
    public func listInstalledApplications() async throws -> [InstalledApplication] {
        try await admitted { try await $0.listInstalledApplications() }
    }

    public func applicationIcon(_ applicationID: String) async throws -> ApplicationIcon {
        try await admitted { try await $0.applicationIcon(applicationID) }
    }

    public func installApplication(at bundleURL: URL) async throws -> String? {
        try await admitted { try await $0.installApplication(at: bundleURL) }
    }

    public func uninstallApplication(_ applicationID: String) async throws {
        try await admitted { try await $0.uninstallApplication(applicationID) }
    }

    public func launchApplication(_ applicationID: String, options: ApplicationLaunchOptions) async throws {
        var launched: IOSDeviceLaunchedProcess?
        // Delivered or not, the action may have started a process: the cues go out either way.
        defer {
            activity.fire()
            processStarts.fire(IOSDeviceProcessStart(
                applicationID: applicationID, pid: launched?.pid, executable: launched?.executable))
        }
        launched = try await admitted(requiringUnlocked: "launchApplication") {
            try await $0.launchApplication(applicationID, options: options)
        }
        if options.relaunch { await processLookup?.forget(applicationID) }
    }

    public func activateApplication(_ applicationID: String) async throws {
        var launched: IOSDeviceLaunchedProcess?
        defer {
            activity.fire()
            processStarts.fire(IOSDeviceProcessStart(
                applicationID: applicationID, pid: launched?.pid, executable: launched?.executable))
        }
        launched = try await admitted(requiringUnlocked: "activateApplication") {
            try await $0.activateApplication(applicationID)
        }
    }

    public func terminateApplication(_ applicationID: String) async throws {
        try await admitted { try await $0.terminateApplication(applicationID) }
        await processLookup?.forget(applicationID)
    }

    public func resetApplication(_ applicationID: String) async throws {
        try await admitted { try await $0.resetApplication(applicationID) }
    }

    public func applicationDetails(_ applicationID: String, includeDataSize: Bool) async throws -> ApplicationDetails {
        try await admitted { try await $0.applicationDetails(applicationID, includeDataSize: includeDataSize) }
    }

    public func clearApplicationData(_ applicationID: String) async throws {
        try await admitted { try await $0.clearApplicationData(applicationID) }
    }

    public func exportApplication(_ applicationID: String, to directory: URL) async throws -> [URL] {
        try await admitted { try await $0.exportApplication(applicationID, to: directory) }
    }

    /// The protocol carries no application: http(s) opens in Safari, a custom scheme answers `invalid_argument`.
    public func openApplicationURL(_ url: URL) async throws {
        defer {
            activity.fire()
            processStarts.fire(IOSDeviceProcessStart(applicationID: nil, pid: nil))
        }
        try await admitted(requiringUnlocked: "openURL") { try await $0.openURL(url) }
    }

    private func admitted<Value: Sendable>(
        requiringUnlocked capability: String? = nil,
        _ operation: @Sendable (IOSDeviceApplicationProvider) async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        guard teardown.withLock({ $0 == nil }) else {
            throw notReady("The physical device session is closed.", reason: "session_closed")
        }
        guard let applications else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This physical device session has no device tools.",
                details: [.init(key: "reason", value: "device_tools_unavailable")]
            )
        }
        if let capability {
            switch await deviceLockState() {
            case .unlocked: break
            case .unlocking: throw TrailError.deviceUnlocking(capability: capability)
            default: throw TrailError.deviceLocked(capability: capability)
            }
        }
        return try await operation(applications)
    }
}

extension IOSDeviceSessionConnection {
    /// The safety rules answer through the Session from here on.
    public func bindSession(_ context: SessionConnectionContext) {
        sessionBinding.bind(context)
    }
}
