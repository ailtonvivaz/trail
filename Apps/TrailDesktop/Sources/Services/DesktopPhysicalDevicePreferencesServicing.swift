import Foundation
import OSLog
import TrailClient

/// The daemon's settings for physical devices (device states E4): today only whether Trail turns
/// a device's Wi-Fi connection on when it is plugged in. The same daemon calls back the CLI, so
/// the Desktop, the CLI and the MCP (`trail_device_preferences_info` and
/// `trail_device_preferences`) cannot drift.
struct DesktopPhysicalDevicePreferences: Hashable, Sendable {
    var turnOnWirelessWhenPlugged: Bool
}

protocol DesktopPhysicalDevicePreferencesServicing: Sendable {
    func physicalDevicePreferences() async throws -> DesktopPhysicalDevicePreferences

    func setPhysicalDevicePreferences(
        _ preferences: DesktopPhysicalDevicePreferences
    ) async throws -> DesktopPhysicalDevicePreferences

    /// The preferences as the daemon pushes them: the current value on subscribing, then every
    /// change by anyone (CLI, another Desktop). No timer: the daemon owns the cadence.
    func observePhysicalDevicePreferences() async
        -> AsyncThrowingStream<DesktopPhysicalDevicePreferences, any Error>
}

extension TrailDesktopService: DesktopPhysicalDevicePreferencesServicing {
    func physicalDevicePreferences() async throws -> DesktopPhysicalDevicePreferences {
        Self.preferences(try await client.physicalDevicePreferences())
    }

    func setPhysicalDevicePreferences(
        _ preferences: DesktopPhysicalDevicePreferences
    ) async throws -> DesktopPhysicalDevicePreferences {
        Self.preferences(try await client.setPhysicalDevicePreferences(
            PhysicalDevicePreferences(turnOnWirelessWhenPlugged: preferences.turnOnWirelessWhenPlugged)
        ))
    }

    func observePhysicalDevicePreferences() async
        -> AsyncThrowingStream<DesktopPhysicalDevicePreferences, any Error> {
        let source = await client.observePhysicalDevicePreferences()
        return AsyncThrowingStream { continuation in
            let forward = Task {
                do {
                    for try await value in source {
                        continuation.yield(Self.preferences(value))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in forward.cancel() }
        }
    }

    private static func preferences(_ value: PhysicalDevicePreferences) -> DesktopPhysicalDevicePreferences {
        DesktopPhysicalDevicePreferences(turnOnWirelessWhenPlugged: value.turnOnWirelessWhenPlugged)
    }
}
