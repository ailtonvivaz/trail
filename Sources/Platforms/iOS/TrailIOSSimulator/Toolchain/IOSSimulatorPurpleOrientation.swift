import Darwin
import Foundation
import ObjectiveC
import TrailRuntime

/// Turns a classic (non-virtual-machine) iOS Simulator the way Simulator.app does: a
/// device-orientation GSEvent sent to the guest's `PurpleWorkspacePort`, which GraphicsServices
/// hands to backboardd. A virtual-machine device (iPhone Duo) takes Device Hub's orientation
/// control instead (`IOSVirtualMachineControl`).
///
/// Wire format from idb `SimulatorApp/GSEvent.h` (MIT, Meta) as used by serve-sim
/// `HIDInjector.sendOrientation` (Apache-2.0).
enum IOSSimulatorPurpleOrientation {
    static let port = "PurpleWorkspacePort"
    private static let eventTypeDeviceOrientationChanged: UInt32 = 50
    private static let eventHostFlag: UInt32 = 0x20000
    private static let messageID: mach_msg_id_t = 0x7B
    /// `align4(4 + 0x6B)`: a GSEvent with a 4-byte orientation payload.
    private static let messageSize: mach_msg_size_t = 108

    /// UIDeviceOrientation values the guest's GraphicsServices accepts (3 is the device turned
    /// with its top to the left: the guest's geometry then reads landscape-left; serve-sim's
    /// names follow the interface instead).
    static func value(for orientation: DevicePhysicalOrientation) throws -> UInt32 {
        switch orientation {
        case .portrait: return 1
        case .portraitUpsideDown: return 2
        case .landscapeLeft: return 3
        case .landscapeRight: return 4
        case .faceUp, .faceDown, .unknown:
            throw TrailError(
                code: .invalidArgument,
                message: "The simulator can be turned only upright or to a landscape orientation.",
                details: [.init(key: "orientation", value: orientation.rawValue)]
            )
        }
    }

    /// Sends the turn to the booted `device` (a CoreSimulator `SimDevice`). Returns once the
    /// message is queued; the guest's screen geometry reports the effect.
    static func send(_ orientation: DevicePhysicalOrientation, to device: NSObject) throws {
        let value = try value(for: orientation)
        let port = try lookupPort(on: device)
        var buffer = [UInt8](repeating: 0, count: 112)
        let result = buffer.withUnsafeMutableBytes { raw -> kern_return_t in
            let base = raw.baseAddress!
            let header = base.assumingMemoryBound(to: mach_msg_header_t.self)
            header.pointee.msgh_bits = mach_msg_bits_t(MACH_MSG_TYPE_COPY_SEND)
            header.pointee.msgh_size = messageSize
            header.pointee.msgh_remote_port = port
            header.pointee.msgh_local_port = mach_port_t(MACH_PORT_NULL)
            header.pointee.msgh_voucher_port = mach_port_t(MACH_PORT_NULL)
            header.pointee.msgh_id = messageID
            // Event type at 0x18, record info size at 0x48, payload at 0x4C.
            base.storeBytes(of: eventTypeDeviceOrientationChanged | eventHostFlag, toByteOffset: 0x18, as: UInt32.self)
            base.storeBytes(of: UInt32(4), toByteOffset: 0x48, as: UInt32.self)
            base.storeBytes(of: value, toByteOffset: 0x4C, as: UInt32.self)
            return mach_msg_send(header)
        }
        guard result == KERN_SUCCESS else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The iOS Simulator did not take the orientation event.",
                retryable: true,
                details: [.init(key: "kern_return", value: String(result))]
            )
        }
    }

    private static func lookupPort(on device: NSObject) throws -> mach_port_t {
        let selector = NSSelectorFromString("lookup:error:")
        guard device.responds(to: selector),
              let implementation = class_getMethodImplementation(Swift.type(of: device), selector)
        else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "CoreSimulator does not expose guest service lookup."
            )
        }
        typealias LookupFn = @convention(c) (
            AnyObject,
            Selector,
            NSString,
            AutoreleasingUnsafeMutablePointer<NSError?>
        ) -> mach_port_t
        var error: NSError?
        let found = unsafeBitCast(implementation, to: LookupFn.self)(device, selector, port as NSString, &error)
        guard found != mach_port_t(MACH_PORT_NULL) else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iOS Simulator does not publish its orientation port.",
                retryable: true,
                details: [
                    .init(key: "service", value: port),
                    .init(key: "cause", value: error.map { "\($0.domain):\($0.code)" } ?? "unknown"),
                ]
            )
        }
        return found
    }
}
