import CTrailIDevice
import Foundation
import TrailIOSDevice

/// The process-termination and notification channels of the Rust library (ABI 9). Each one owns its
/// service connection in the library and is ended by `IDeviceChannel.close()`.
extension IDeviceGeneration {
    func openTerminationMonitor(
        pid: UInt32,
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel {
        try await openStateChannel(what: "process termination", events: events) { handle, context, out in
            trail_idevice_generation_process_termination_open(handle.pointer, pid, idevice_channel_event, context, &out)
        }
    }

    func openNotifications(
        _ names: [String],
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel {
        let namesJSON = try Self.jsonText(names, what: "notification names")
        return try await openStateChannel(what: "notifications", events: events) { handle, context, out in
            namesJSON.withCString { names in
                trail_idevice_generation_notifications_open(handle.pointer, names, idevice_channel_event, context, &out)
            }
        }
    }

    func openRegionalWatch(
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel {
        try await openStateChannel(what: "regional changes", events: events) { handle, context, out in
            trail_idevice_generation_regional_watch_open(handle.pointer, idevice_channel_event, context, &out)
        }
    }
}
