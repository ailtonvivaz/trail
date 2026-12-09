import Foundation
import TrailRuntime
import XPC

/// What the guest's motion provider advertises (`querymotioncapabilities`). A capability it does
/// not mention is not supported, the same as one it reports `false`.
struct IOSCoreDeviceMotionCapabilities: Sendable, Equatable {
    /// Only foldable device types (iPhone Duo) report a hinge.
    let hingeAngle: Bool
    let deviceMotionState: Bool
}

/// One hinge measurement: `0` closed … `180` flat. Device Hub's closed pose reads ≈3°, its open
/// pose ≈130° (Baguette).
struct IOSHingeAngleSample: Sendable, Equatable {
    let degrees: Double
    /// Host `systemUptime` (seconds) at which the guest measured it; the guest shares the host's
    /// Mach clock, so this is comparable with `ProcessInfo.processInfo.systemUptime`.
    let uptime: TimeInterval
}

/// The device's physical orientation as the guest's motion provider reports it
/// (`streamdevicemotionstate`): what Device Hub's orientation picker or a pose set, whatever the
/// foreground app's interface does.
struct IOSDeviceMotionStateSample: Sendable, Equatable {
    /// Includes face up/down.
    let orientation: DevicePhysicalOrientation
    /// Named after `DeviceMotionStateSnapshot`'s non-flat orientation, but on iPhone Duo
    /// (Xcode 27.2) it read 2 in a landscape-left tent and lagged a pose change: not trusted.
    let nonFlatOrientation: DevicePhysicalOrientation
    let orientationLocked: Bool
    let uptime: TimeInterval
}

/// The `monitormotion` feature: capability query and the `streamhingeangle` push stream.
/// Shapes derived from idb `SimulatorMotionCapability.swift`/`SimulatorHingeProtocol.swift`
/// (MIT, Meta).
enum IOSCoreDeviceMotion {
    static let service = "com.apple.coredevice.feature.monitormotion"
    static let capabilitiesAction = "com.apple.coredevice.action.querymotioncapabilities"
    static let hingeStreamAction = "com.apple.coredevice.action.streamhingeangle"
    static let motionStateStreamAction = "com.apple.coredevice.action.streamdevicemotionstate"

    static let degreesSymbol = "°"
    private static let maximumSamplesPerEvent = 64
    /// Guest and host read the same clock; this only absorbs rounding in the reported double.
    private static let futureToleranceSeconds: TimeInterval = 0.05

    static func capabilities(reply: xpc_object_t) throws -> IOSCoreDeviceMotionCapabilities {
        let output = try IOSCoreDeviceWire.output(of: reply, action: capabilitiesAction)
        return try IOSCoreDeviceMotionCapabilities(
            hingeAngle: output.optionalBool("hingeAngle") ?? false,
            deviceMotionState: output.optionalBool("deviceMotionState") ?? false
        )
    }

    /// `streamhingeangle` input: push on a change of `thresholdDegrees` at most every
    /// `intervalNanoseconds`, tagged with `sideChannel`.
    static func hingeStreamInput(
        sideChannel: UUID,
        thresholdDegrees: Double = 0.1,
        intervalNanoseconds: UInt64 = 100_000_000
    ) -> xpc_object_t {
        let actualInput = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_value(actualInput, "changeThreshold", measurement(degrees: thresholdDegrees))
        xpc_dictionary_set_value(actualInput, "updateInterval", duration(nanoseconds: intervalNanoseconds))
        return IOSCoreDeviceWire.streamInput(sideChannel: sideChannel, actualInput: actualInput)
    }

    /// The valid samples of one pushed event, oldest first. A sample the provider marks invalid is
    /// skipped; one from the future, outside `0...180`, or in a unit other than degrees is malformed.
    static func hingeSamples(event: xpc_object_t, sideChannel: UUID, now: TimeInterval) throws -> [IOSHingeAngleSample] {
        let elements = try IOSCoreDeviceWire.pushedElements(of: event, sideChannel: sideChannel)
        guard elements.count <= maximumSamplesPerEvent else {
            throw IOSXPCDictionary.malformed("event.elements", "holds too many samples")
        }
        var samples: [IOSHingeAngleSample] = []
        for (index, element) in elements.enumerated() {
            let sample = try IOSXPCDictionary(element, path: "event.elements[\(index)]")
            guard try sample.bool("isAngleValid") else { continue }
            let uptime = try sample.double("timestamp")
            guard uptime <= now + futureToleranceSeconds else {
                throw IOSXPCDictionary.malformed("\(sample.path).timestamp", "is in the future")
            }
            let angle = try sample.dictionary("angle")
            let symbol = try angle.dictionary("unit").string("symbol")
            guard symbol == degreesSymbol else {
                throw IOSXPCDictionary.malformed("\(angle.path).unit.symbol", "is not degrees")
            }
            let degrees = try angle.double("value")
            guard (0 ... 180).contains(degrees) else {
                throw IOSXPCDictionary.malformed("\(angle.path).value", "is outside 0...180")
            }
            samples.append(IOSHingeAngleSample(degrees: degrees, uptime: uptime))
        }
        return samples.sorted { $0.uptime < $1.uptime }
    }

    /// `streamdevicemotionstate` input: the provider refuses one without `actualInput`.
    static func motionStateStreamInput(
        sideChannel: UUID,
        intervalNanoseconds: UInt64 = 100_000_000
    ) -> xpc_object_t {
        let actualInput = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_value(actualInput, "updateInterval", duration(nanoseconds: intervalNanoseconds))
        return IOSCoreDeviceWire.streamInput(sideChannel: sideChannel, actualInput: actualInput)
    }

    /// The samples of one pushed motion-state event, oldest first. The provider names its fields
    /// `propertyA`/`B`/`C`, in the order of `DeviceMotionStateSnapshot`'s current orientation,
    /// non-flat orientation and orientation lock; measured on iPhone Duo (Xcode 27.2): portrait
    /// reads 1, landscape-left 3.
    static func motionStateSamples(event: xpc_object_t, sideChannel: UUID) throws -> [IOSDeviceMotionStateSample] {
        let elements = try IOSCoreDeviceWire.pushedElements(of: event, sideChannel: sideChannel)
        guard elements.count <= maximumSamplesPerEvent else {
            throw IOSXPCDictionary.malformed("event.elements", "holds too many samples")
        }
        return try elements.enumerated().map { index, element in
            let sample = try IOSXPCDictionary(element, path: "event.elements[\(index)]")
            let properties = try sample.dictionary("properties")
            return try IOSDeviceMotionStateSample(
                orientation: orientation(properties.dictionary("propertyA").integer("int")),
                nonFlatOrientation: orientation(properties.dictionary("propertyB").integer("int")),
                orientationLocked: properties.dictionary("propertyC").integer("int") != 0,
                uptime: sample.double("timestamp")
            )
        }
        .sorted { $0.uptime < $1.uptime }
    }

    /// `UIDeviceOrientation` raw values.
    static func orientation(_ raw: Int64) -> DevicePhysicalOrientation {
        switch raw {
        case 1: .portrait
        case 2: .portraitUpsideDown
        case 3: .landscapeLeft
        case 4: .landscapeRight
        case 5: .faceUp
        case 6: .faceDown
        default: .unknown
        }
    }

    /// A CoreDevice measurement in plain degrees.
    private static func measurement(degrees: Double) -> xpc_object_t {
        let converter = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_double(converter, "coefficient", 1)
        xpc_dictionary_set_double(converter, "constant", 0)
        let unit = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(unit, "symbol", degreesSymbol)
        xpc_dictionary_set_value(unit, "converter", converter)
        let measurement = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_double(measurement, "value", degrees)
        xpc_dictionary_set_value(measurement, "unit", unit)
        return measurement
    }

    /// A CoreDevice duration: `[signed high, unsigned low]` attoseconds.
    private static func duration(nanoseconds: UInt64) -> xpc_object_t {
        let (attoseconds, overflow) = nanoseconds.multipliedReportingOverflow(by: 1_000_000_000)
        let value = xpc_array_create(nil, 0)
        xpc_array_set_int64(value, XPC_ARRAY_APPEND, 0)
        xpc_array_set_uint64(value, XPC_ARRAY_APPEND, overflow ? .max : attoseconds)
        return value
    }
}
