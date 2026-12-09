import CTrailIDevice
import Dispatch
import Foundation
import Synchronization
import TrailIOSDevice
import TrailLogging

/// `IOSDirectNetworkTransport` over the Rust library (ABI 18): the endpoint registry and the heartbeat presence.
public struct IDeviceDirectNetworkTransport: IOSDirectNetworkTransport {
    public init() {}

    public func setEndpoint(udid: String, ip: String, pairRecord: Data) throws {
        guard TrailIDeviceLibrary.isCompatible() else {
            throw IOSDirectNetworkFailure("The physical device library has an unexpected version.")
        }
        let raw: UnsafeMutablePointer<CChar>? = udid.withCString { udidPointer in
            ip.withCString { ipPointer in
                pairRecord.withUnsafeBytes { bytes in
                    trail_idevice_direct_endpoint_set(
                        udidPointer, ipPointer, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count
                    )
                }
            }
        }
        guard let raw else { throw IOSDirectNetworkFailure("The library refused the endpoint arguments.") }
        defer { trail_idevice_string_free(raw) }
        if let failure = Self.failure(in: Data(String(cString: raw).utf8)) { throw failure }
    }

    public func clearEndpoint(udid: String) {
        udid.withCString { trail_idevice_direct_endpoint_clear($0) }
    }

    public func openPresence(
        udid: String,
        onEvent: @escaping @Sendable (IOSPresenceEvent) -> Void
    ) throws -> any IOSPresenceHandle {
        guard TrailIDeviceLibrary.isCompatible() else {
            throw IOSDirectNetworkFailure("The physical device library has an unexpected version.")
        }
        // The library calls back on its own thread and must not be blocked: events hop to a serial queue.
        let box = PresenceCallbackBox(onEvent: onEvent)
        let context = Unmanaged.passRetained(box).toOpaque()
        var errorJSON: UnsafeMutablePointer<CChar>?
        let presence = udid.withCString { trail_idevice_presence_open($0, presenceCallback, context, &errorJSON) }
        defer { if let errorJSON { trail_idevice_string_free(errorJSON) } }
        guard let presence else {
            Unmanaged<PresenceCallbackBox>.fromOpaque(context).release()
            let message = errorJSON.flatMap { Self.failure(in: Data(String(cString: $0).utf8))?.message }
            throw IOSDirectNetworkFailure(message ?? "The heartbeat could not start.")
        }
        return PresenceHandle(presence: presence, box: box)
    }

    /// `{"ok":false,"error":{"kind":...,"message":...}}` as a failure; nil for `{"ok":true,...}`.
    static func failure(in json: Data) -> IOSDirectNetworkFailure? {
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else {
            return IOSDirectNetworkFailure("The library answered something unreadable.")
        }
        if object["ok"] as? Bool == true { return nil }
        let error = object["error"] as? [String: Any]
        return IOSDirectNetworkFailure(error?["message"] as? String ?? "The library refused the request.")
    }

    static func event(kind: Int32, json: Data) -> IOSPresenceEvent? {
        let object = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:]
        switch kind {
        case Int32(TRAIL_IDEVICE_PRESENCE_EVENT_ALIVE):
            return .alive(intervalSeconds: object["interval"] as? Int ?? 0)
        case Int32(TRAIL_IDEVICE_PRESENCE_EVENT_LOST):
            return .lost(reason: object["reason"] as? String ?? "connection", message: object["message"] as? String ?? "")
        default:
            return nil
        }
    }
}

/// Lives from `presence_open` to `close()`: the library holds an unretained pointer to it.
private final class PresenceCallbackBox: Sendable {
    let onEvent: @Sendable (IOSPresenceEvent) -> Void
    let queue = DispatchQueue(label: "app.vivaz.trail.ios-presence-events")

    init(onEvent: @escaping @Sendable (IOSPresenceEvent) -> Void) {
        self.onEvent = onEvent
    }
}

private let presenceCallback: TrailIDevicePresenceCallback = { context, kind, json in
    guard let context, let json else { return }
    let box = Unmanaged<PresenceCallbackBox>.fromOpaque(context).takeUnretainedValue()
    let data = Data(String(cString: json).utf8)
    guard let event = IDeviceDirectNetworkTransport.event(kind: kind, json: data) else { return }
    box.queue.async { box.onEvent(event) }
}

private final class PresenceHandle: IOSPresenceHandle, Sendable {
    /// The library handle as an address (an `OpaquePointer` is not `Sendable`); 0 once closed.
    private let address: Mutex<UInt>
    private let box: PresenceCallbackBox

    init(presence: OpaquePointer, box: PresenceCallbackBox) {
        self.address = Mutex(UInt(bitPattern: presence))
        self.box = box
    }

    /// Returns once the library's thread ended; no callback fires afterwards (events already queued may still run).
    func close() {
        let taken = address.withLock { current -> UInt in
            defer { current = 0 }
            return current
        }
        guard let pointer = OpaquePointer(bitPattern: taken) else { return }
        trail_idevice_presence_close(pointer)
        Unmanaged.passUnretained(box).release()
    }

    deinit { close() }
}
