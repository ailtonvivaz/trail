import CTrailIDevice
import Foundation
import TrailIOSDevice
import TrailRuntime

/// `IOSLockdownReading` over the Rust library (`trail_idevice_lockdown_values_json`): idevice opens
/// the lockdown TLS session with the pairing record usbmuxd holds, which Swift cannot do alone.
public struct IDeviceLockdownReader: IOSLockdownReading {
    public init() {}

    public func readValues(udid: String, transport: DeviceTransport) async throws -> IOSLockdownValues {
        guard TrailIDeviceLibrary.isCompatible() else {
            throw IOSLockdownFailure.other("The physical device library has an unexpected version.")
        }
        // The Rust call blocks (bounded to 10 s by the library): keep it off the cooperative pool.
        let json: Data? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: Self.callLibrary(udid: udid, transport: transport))
            }
        }
        guard let json else {
            throw IOSLockdownFailure.other("The physical device library returned nothing.")
        }
        return try IOSLockdownJSON.decode(json)
    }

    /// One lockdown read over `transport` (the device's active transport: USB wins when both are present).
    public static func callLibrary(udid: String, transport: DeviceTransport = .usb) -> Data? {
        let code = TrailIDeviceLibrary.transportCode(transport)
        guard let raw = udid.withCString({ trail_idevice_lockdown_values_json($0, code) }) else {
            return nil
        }
        defer { trail_idevice_string_free(raw) }
        return Data(String(cString: raw).utf8)
    }
}

extension IDeviceLockdownReader: IOSWirelessEnabling {
    public func enableWireless(udid: String, transport: DeviceTransport) async throws -> IOSWirelessSwitches {
        guard TrailIDeviceLibrary.isCompatible() else {
            throw IOSLockdownFailure.other("The physical device library has an unexpected version.")
        }
        // The Rust call blocks (bounded to 10 s by the library): keep it off the cooperative pool.
        let json: Data? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let raw = udid.withCString { trail_idevice_lockdown_enable_wifi_json($0, TrailIDeviceLibrary.transportCode(transport)) }
                guard let raw else { return continuation.resume(returning: nil) }
                defer { trail_idevice_string_free(raw) }
                continuation.resume(returning: Data(String(cString: raw).utf8))
            }
        }
        guard let json else {
            throw IOSLockdownFailure.other("The physical device library returned nothing.")
        }
        return try IOSWirelessSwitchesJSON.decode(json)
    }
}

extension IDeviceLockdownReader: IOSDDIStatusReading {
    public func readStatus(udid: String, transport: DeviceTransport) async throws -> IOSDDIStatus {
        guard TrailIDeviceLibrary.isCompatible() else {
            throw IOSLockdownFailure.other("The physical device library has an unexpected version.")
        }
        // The Rust call blocks (bounded to 10 s by the library): keep it off the cooperative pool.
        let json: Data? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let raw = udid.withCString { trail_idevice_ddi_status_json($0, TrailIDeviceLibrary.transportCode(transport)) }
                guard let raw else { return continuation.resume(returning: nil) }
                defer { trail_idevice_string_free(raw) }
                continuation.resume(returning: Data(String(cString: raw).utf8))
            }
        }
        guard let json else {
            throw IOSLockdownFailure.other("The physical device library returned nothing.")
        }
        return try IOSDDIStatusJSON.decode(json)
    }
}

extension IDeviceLockdownReader: IOSWirelessStateReading {
    /// The Wi-Fi switches as the lockdown values read them: a read, never a write.
    public func readWirelessState(udid: String, transport: DeviceTransport) async throws -> IOSWirelessState {
        IOSWirelessState(connectionsEnabled: try await readValues(udid: udid, transport: transport).wifiConnectionsEnabled)
    }
}
