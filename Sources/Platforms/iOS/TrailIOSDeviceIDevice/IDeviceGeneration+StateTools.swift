import CTrailIDevice
import Foundation
import Synchronization
import TrailIOSDevice
import TrailLogging

private let stateLogger = TrailLogger(.ios, "idevice-state-tools")

/// A live location simulation of the library; whoever holds one serializes its use (`locationHold`'s lock).
struct IDeviceLocationHandle: @unchecked Sendable {
    let pointer: OpaquePointer
}

/// The device-state tools over the Rust library (T2, ABI 9): location simulation, the clipboard, appearance and
/// accessibility settings, and the performance channels. Blocking calls run on `toolsQueue`, like the other tools.
extension IDeviceGeneration: IOSDeviceLocationServices, IOSDeviceClipboardServices,
    IOSDeviceConfigurationServices, IOSDevicePerformanceServices
{
    // MARK: Location

    func simulateLocation(latitude: Double, longitude: Double) async throws {
        let json: Data?? = await onTools { handle in
            self.locationHold.withLock { held -> Data? in
                var out: UnsafeMutablePointer<CChar>?
                if let current = held {
                    trail_idevice_location_simulation_set(current.pointer, latitude, longitude, &out)
                    let answer = Self.string(out)
                    // A task that ended (the link dropped) never recovers: end the handle, the next call reopens.
                    if answer.map(Self.isFailure) ?? true {
                        held = nil
                        Self.closeLocation(current)
                    }
                    return answer
                }
                let opened = trail_idevice_generation_location_simulation_open(handle.pointer, latitude, longitude, &out)
                held = opened.map(IDeviceLocationHandle.init(pointer:))
                return Self.string(out)
            }
        }
        guard let json = json ?? nil else { throw Self.closedFailure }
        try IOSDeviceServicesJSON.decodeAck(json)
    }

    func clearSimulatedLocation() async throws {
        let json: Data?? = await onTools { handle in
            self.locationHold.withLock { held -> Data? in
                if let current = held {
                    held = nil
                    var out: UnsafeMutablePointer<CChar>?
                    trail_idevice_location_simulation_close(current.pointer, &out)
                    // Confirmed by the device: done. Otherwise fall through to a standalone clear.
                    if let answer = Self.string(out), !Self.isFailure(answer) { return answer }
                    stateLogger.debug("the held location simulation did not confirm its clear; clearing standalone")
                }
                return Self.string(trail_idevice_generation_location_clear_json(handle.pointer))
            }
        }
        guard let json = json ?? nil else { throw Self.closedFailure }
        try IOSDeviceServicesJSON.decodeAck(json)
    }

    /// Ends the held simulation when the generation closes (best effort: a dead tunnel cannot confirm it, which is
    /// what the restore ledger is for).
    func closeLocationHold() {
        guard let held = locationHold.withLock({ held -> IDeviceLocationHandle? in
            defer { held = nil }
            return held
        }) else { return }
        Self.closeLocation(held)
    }

    private static func closeLocation(_ handle: IDeviceLocationHandle) {
        var out: UnsafeMutablePointer<CChar>?
        trail_idevice_location_simulation_close(handle.pointer, &out)
        if let answer = string(out), isFailure(answer) {
            stateLogger.debug("a location simulation did not confirm its clear on close")
        }
    }

    private static func isFailure(_ json: Data) -> Bool {
        do {
            try IOSDeviceServicesJSON.decodeAck(json)
            return false
        } catch {
            return true
        }
    }

    // MARK: Clipboard

    func readClipboard() async throws -> IOSDeviceClipboardSnapshot {
        let json = try await stateJSON { handle in trail_idevice_generation_pasteboard_json(handle.pointer) }
        return try IOSDeviceServicesJSON.decodeClipboard(json)
    }

    func writeClipboardText(_ text: String) async throws {
        let json = try await stateJSON { handle in
            text.withCString { trail_idevice_generation_pasteboard_set_text_json(handle.pointer, $0) }
        }
        try IOSDeviceServicesJSON.decodeAck(json)
    }

    func openClipboardChanges(
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel {
        try await openStateChannel(what: "clipboard changes", events: events) { handle, context, out in
            trail_idevice_generation_pasteboard_changes_open(handle.pointer, idevice_channel_event, context, &out)
        }
    }

    // MARK: Settings

    func readSettings() async throws -> IOSDeviceConfigurationSnapshot {
        let json = try await stateJSON { handle in trail_idevice_generation_configuration_json(handle.pointer) }
        return try IOSDeviceServicesJSON.decodeConfiguration(json)
    }

    func applySetting(_ setting: IOSDeviceConfigurationSetting, valueJSON: String) async throws {
        let json = try await stateJSON { handle in
            setting.rawValue.withCString { setting in
                valueJSON.withCString { value in
                    trail_idevice_generation_configuration_set_json(handle.pointer, setting, value)
                }
            }
        }
        try IOSDeviceServicesJSON.decodeAck(json)
    }

    // MARK: Performance

    func openSysmon(
        pid: UInt32?,
        intervalMilliseconds: UInt32,
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel {
        try await openStateChannel(what: "CPU and memory sampling", events: events) { handle, context, out in
            trail_idevice_generation_sysmontap_open(
                handle.pointer, pid.map { Int64($0) } ?? -1, intervalMilliseconds,
                idevice_channel_event, context, &out
            )
        }
    }

    func openGraphics(
        intervalMilliseconds: UInt32,
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel {
        try await openStateChannel(what: "frame-rate sampling", events: events) { handle, context, out in
            trail_idevice_generation_graphics_open(
                handle.pointer, intervalMilliseconds, idevice_channel_event, context, &out
            )
        }
    }

    // MARK: Plumbing

    /// One library call that answers a JSON string; throws `IOSDeviceServiceFailure`.
    private func stateJSON(
        _ body: @escaping @Sendable (IDeviceGenerationHandle) -> UnsafeMutablePointer<CChar>?
    ) async throws -> Data {
        let json = await onTools { handle -> Data? in Self.string(body(handle)) }
        guard let json = json ?? nil else { throw Self.closedFailure }
        return json
    }

    /// Opens one of the library's event channels. The Rust call blocks (bounded by the library); `close` waits for
    /// it on `toolsQueue`'s barrier. The sink is retained for the library from open until the channel's close.
    func openStateChannel(
        what: String,
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void,
        open: @escaping @Sendable (
            IDeviceGenerationHandle, UnsafeMutableRawPointer, inout UnsafeMutablePointer<CChar>?
        ) -> OpaquePointer?
    ) async throws -> any IOSDeviceChannel {
        let sink = IDeviceChannelEventSink(events)
        let opened = await onTools { handle -> (IDeviceChannelHandle?, Data?) in
            let context = sink.retainForLibrary()
            var out: UnsafeMutablePointer<CChar>?
            let channel = open(handle, context, &out)
            return (channel.map(IDeviceChannelHandle.init(pointer:)), Self.string(out))
        }
        guard let opened else {
            sink.release()
            throw Self.closedFailure
        }
        do {
            guard let json = opened.1 else { throw Self.silentFailure }
            try IOSDeviceServicesJSON.decodeAck(json)
        } catch {
            if let handle = opened.0 {
                // Opened but unreadable: end it rather than leave a stream running on the device.
                do {
                    try await IDeviceChannel(handle: handle, sink: sink, queue: toolsQueue).close()
                } catch {
                    stateLogger.debug(
                        "an unreadable channel open could not be ended",
                        ["what": .private(what), "error.type": .type(of: error), "error": .error(error)]
                    )
                }
            } else {
                sink.release()
            }
            throw error
        }
        guard let handle = opened.0 else {
            sink.release()
            throw IOSDeviceServiceFailure.other("The \(what) channel opened without a handle.")
        }
        return IDeviceChannel(handle: handle, sink: sink, queue: toolsQueue)
    }
}
