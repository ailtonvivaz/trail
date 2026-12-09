import Foundation
import IOKit
import Synchronization
import TrailRuntime
import XPC

/// A report from one of the controls of the simulator's virtual-machine provider, the ones Device
/// Hub's hinge slider and orientation picker send. The guest's `locationd` turns it into a hinge
/// angle or a device orientation.
///
/// Wire format from idb `IndigoVendorDefinedEvent.virtualMachineControl` (MIT, Meta) and sim-use
/// `VendorDefinedHID.swift` (Apache-2.0), plan E1/E2.
enum IOSVirtualMachineControl: Sendable, Equatable {
    /// `0` closed … `180` flat.
    case hinge(degrees: Double)
    case orientation(IOSVirtualMachineOrientation)

    static let service = "com.apple.coredevice.feature.remote.hid.vendordefined"
    static let provider = "com.apple.Virtualization.VirtualMachines"
    static let usagePage: UInt64 = 0xFF61
    static let usage: UInt64 = 0x5B

    var source: String {
        switch self {
        case .hinge: "hinge-slider-control"
        case .orientation: "orientation-picker-control"
        }
    }

    /// The dictionary the provider reads. Built as a CF dictionary so its serialized key order
    /// (CF hash order) is the same on every call, unlike a bridged Swift `Dictionary`.
    var payload: NSDictionary {
        let value: Any
        let type: String
        switch self {
        case let .hinge(degrees):
            (value, type) = (NSNumber(value: degrees), "range")
        case let .orientation(orientation):
            (value, type) = (orientation.rawValue as NSString, "enum")
        }
        let payload = NSMutableDictionary()
        payload["provider"] = Self.provider as NSString
        payload["source"] = source as NSString
        payload["type"] = type as NSString
        payload["value"] = value
        return payload
    }

    func validated() throws -> Self {
        if case let .hinge(degrees) = self, !(degrees.isFinite && (0 ... 180).contains(degrees)) {
            throw TrailError(
                code: .invalidArgument,
                message: "A hinge angle must be between 0 and 180 degrees.",
                details: [.init(key: "degrees", value: String(degrees))]
            )
        }
        return self
    }

    /// The payload as an IOKit binary property list (`OSSerializeBinary`), serialized by IOKit's
    /// own `IOCFSerialize` so the guest's `OSUnserializeBinary` reads exactly what it expects.
    func serializedPayload() throws -> Data {
        guard let serialized = IOCFSerialize(
            try validated().payload as CFDictionary,
            CFOptionFlags(kIOCFSerializeToBinary)
        ) else {
            throw TrailError(
                code: .internal,
                message: "The virtual-machine control report could not be serialized.",
                details: [.init(key: "source", value: source)]
            )
        }
        return serialized as Data
    }

    /// The `dtuhidd` `IndigoVendorDefinedEvent` carrying this report.
    func message() throws -> xpc_object_t {
        let data = try serializedPayload()
        let payload = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_uint64(payload, "usagePage", Self.usagePage)
        xpc_dictionary_set_uint64(payload, "usage", Self.usage)
        xpc_dictionary_set_uint64(payload, "version", 0)
        data.withUnsafeBytes { buffer in
            xpc_dictionary_set_data(payload, "data", buffer.baseAddress!, buffer.count)
        }
        let message = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(message, "messageType", "IndigoVendorDefinedEvent")
        xpc_dictionary_set_bool(message, "isBarrier", false)
        xpc_dictionary_set_string(message, "featureIdentifier", Self.service)
        xpc_dictionary_set_value(message, "payload", payload)
        return message
    }

    /// `dtuhidd` answers a bare barrier once everything sent before it has been dispatched.
    static func barrier() -> xpc_object_t {
        let message = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_bool(message, "isBarrier", true)
        return message
    }
}

/// Device orientations the orientation picker accepts, in the provider's vocabulary (device
/// convention: `landscapeLeft` turns the interface to landscape-right).
enum IOSVirtualMachineOrientation: String, Sendable, Equatable, CaseIterable {
    case portrait
    case portraitUpsideDown = "pud"
    case landscapeLeft = "landscape-left"
    case landscapeRight = "landscape-right"
}

/// Drives the hinge and orientation of a simulator through the guest `dtuhidd` vendor-defined
/// service, over one connection held for the life of the Session.
///
/// `dtuhidd` creates its per-peer services when a peer first speaks (~0.8 s, sim-use plan E5) and
/// drops them, with any report not yet taken, when the peer disconnects. So the connection is
/// kept, activated once by a barrier round trip plus a tail, and every report is followed by a
/// barrier so `apply` returns only once the daemon has dispatched it. The effect on the device
/// (fold angle, lit panel) is confirmed by reading CoreDevice back, not here.
final class IOSVirtualMachineControlWriter: Sendable {
    struct Timing: Sendable {
        /// Covers a demand launch of `dtuhidd`.
        var barrierTimeoutNanoseconds: UInt64 = 4_000_000_000
        /// The new peer's services appearing after its first message.
        var activationTailNanoseconds: UInt64 = 800_000_000
    }

    private struct State {
        var channel: (any IOSCoreDeviceChannel)?
        var activated = false
    }

    private let connect: @Sendable () throws -> any IOSCoreDeviceChannel
    private let timing: Timing
    private let state = Mutex(State())
    /// Serializes `apply`, so activation runs once and reports keep their order.
    private let gate = IOSCoreDeviceAsyncGate()

    init(timing: Timing = .init(), connect: @escaping @Sendable () throws -> any IOSCoreDeviceChannel) {
        self.timing = timing
        self.connect = connect
    }

    func apply(_ control: IOSVirtualMachineControl) async throws {
        let message = IOSXPCReply(object: try control.message())
        try await gate.run {
            let channel = try currentChannel()
            if !state.withLock({ $0.activated }) {
                try await barrier(on: channel)
                try await Task.sleep(nanoseconds: timing.activationTailNanoseconds)
                state.withLock { $0.activated = true }
            }
            do {
                try channel.send(message.object)
                try await barrier(on: channel)
            } catch {
                IOSSimulatorLog.runtime.debug(
                    "virtual-machine control report not confirmed; source=\(control.source, privacy: .private) cause=\(error: error)"
                )
                drop(channel)
                throw error
            }
        }
    }

    func close() {
        let channel = state.withLock { current in
            defer { current = State() }
            return current.channel
        }
        channel?.cancel()
    }

    private func currentChannel() throws -> any IOSCoreDeviceChannel {
        if let channel = state.withLock({ $0.channel }), !channel.isInvalidated {
            return channel
        }
        let channel = try connect()
        state.withLock { $0 = State(channel: channel, activated: false) }
        return channel
    }

    /// A channel whose report was not confirmed may have lost its peer services; the next report
    /// reconnects and re-activates.
    private func drop(_ channel: any IOSCoreDeviceChannel) {
        state.withLock { current in
            if current.channel.map({ $0 as AnyObject }) === (channel as AnyObject) { current = State() }
        }
        channel.cancel()
    }

    private func barrier(on channel: any IOSCoreDeviceChannel) async throws {
        _ = try await channel.request(
            IOSVirtualMachineControl.barrier(),
            timeoutNanoseconds: timing.barrierTimeoutNanoseconds
        )
    }
}
