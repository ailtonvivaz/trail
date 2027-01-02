import Foundation
import TrailClient

/// Platform setup (`setup`, topic `platformSetup`): what each platform needs before it has a
/// device, and the daemon-owned job that gets it there. One document in the daemon, the same the
/// CLI (`trail setup`) and the MCP (`setup`) read and change.
protocol DesktopPlatformSetupServicing: Sendable {
    func observePlatformSetup() async -> AsyncThrowingStream<DesktopObserved<TrailPlatformSetupSnapshot>, any Error>
    /// Starts the platform's plan (the click is the consent) with the license ids the row showed.
    /// `components` (`platform-tools`) sets up only those pieces (Android's adb alone); empty is the whole plan.
    func startPlatformSetup(platform: DevicePlatform, acceptedLicenses: [String], components: [String]) async throws
    /// Starts one more device of a model and system (the sidebar's New iPhone Simulator / New Android
    /// Emulator): the plan is that combination's download, install and create. The click is the consent.
    func addPlatformDevice(
        platform: DevicePlatform,
        model: String,
        build: String?,
        systemVersion: String?,
        name: String,
        acceptedLicenses: [String]
    ) async throws
    /// Cancels the platform's own job, or the one of an optional component.
    func cancelPlatformSetup(platform: DevicePlatform, component: String?) async throws
    /// Removes an optional component Trail installed (the confirmation is the consent).
    func removePlatformComponent(platform: DevicePlatform, component: String) async throws
    /// Detects every platform again now; the answer arrives on the topic.
    func detectPlatformSetup() async throws
    func platformSetupLicenseText(platform: DevicePlatform, id: String) async throws -> String
}

extension DesktopPlatformSetupServicing {
    func startPlatformSetup(platform: DevicePlatform, acceptedLicenses: [String]) async throws {
        try await startPlatformSetup(platform: platform, acceptedLicenses: acceptedLicenses, components: [])
    }
}

extension TrailDesktopService: DesktopPlatformSetupServicing {
    func observePlatformSetup() async -> AsyncThrowingStream<DesktopObserved<TrailPlatformSetupSnapshot>, any Error> {
        Self.desktopObservation(client.observe(.platformSetup), topic: "platformSetup") { $0 }
    }

    func startPlatformSetup(platform: DevicePlatform, acceptedLicenses: [String], components: [String]) async throws {
        try await client.startPlatformSetup(
            platform: platform, confirm: true, acceptedLicenses: acceptedLicenses, components: components
        )
    }

    func addPlatformDevice(
        platform: DevicePlatform,
        model: String,
        build: String?,
        systemVersion: String?,
        name: String,
        acceptedLicenses: [String]
    ) async throws {
        try await client.startPlatformSetup(
            platform: platform,
            confirm: true,
            build: build,
            model: model,
            acceptedLicenses: acceptedLicenses,
            systemVersion: systemVersion,
            deviceName: name
        )
    }

    func cancelPlatformSetup(platform: DevicePlatform, component: String?) async throws {
        try await client.cancelPlatformSetup(platform: platform, component: component)
    }

    func removePlatformComponent(platform: DevicePlatform, component: String) async throws {
        try await client.removePlatformComponent(platform: platform, component: component, confirm: true)
    }

    func detectPlatformSetup() async throws {
        try await client.detectPlatformSetup()
    }

    func platformSetupLicenseText(platform: DevicePlatform, id: String) async throws -> String {
        try await client.platformSetupLicense(platform: platform, id: id).text
    }
}
