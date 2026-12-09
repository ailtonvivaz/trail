import CoreGraphics
import Foundation
import Testing
import TrailRuntime
import XPC
@testable import TrailIOSSimulator

@Suite("CoreDevice envelope, display report and motion decoding")
struct CoreDeviceProtocolTests {
    private let udid = "3A18E1AA-E329-473A-84FE-742289A28408"

    // MARK: Envelope

    @Test("A request carries the DDI envelope with the installed version split into components")
    func requestEnvelope() throws {
        let version = try IOSCoreDeviceVersion("651.13.4")
        let invocation = UUID()
        let message = IOSCoreDeviceWire.request(
            action: IOSCoreDeviceDisplayInfo.action,
            deviceIdentifier: udid,
            version: version,
            invocationIdentifier: invocation
        )
        let fields = try IOSXPCDictionary(message, path: "request")

        #expect(try fields.string("CoreDevice.actionIdentifier") == "com.apple.coredevice.action.displayinfo")
        #expect(try fields.string("CoreDevice.deviceIdentifier") == udid)
        #expect(try fields.string("CoreDevice.invocationIdentifier") == invocation.uuidString)
        let protocolVersion = try fields.value("CoreDevice.CoreDeviceDDIProtocolVersion")
        #expect(xpc_get_type(protocolVersion) == XPC_TYPE_INT64)
        #expect(xpc_int64_get_value(protocolVersion) == 1)
        let versionFields = try fields.dictionary("CoreDevice.coreDeviceVersion")
        #expect(try versionFields.string("stringValue") == "651.13.4")
        #expect(try versionFields.integer("originalComponentsCount") == 3)
        let components = try versionFields.array("components")
        #expect(components.map { xpc_get_type($0) == XPC_TYPE_UINT64 } == [true, true, true])
        #expect(components.map(xpc_uint64_get_value) == [651, 13, 4])
        #expect(xpc_dictionary_get_count(try fields.dictionary("CoreDevice.input").object) == 0)
    }

    @Test("A version with a non-numeric component is refused")
    func versionParsing() {
        #expect(throws: TrailError.self) { try IOSCoreDeviceVersion("651.x") }
        #expect(throws: TrailError.self) { try IOSCoreDeviceVersion("") }
        #expect(throws: TrailError.self) { try IOSCoreDeviceVersion("651..4") }
    }

    @Test("A stream input carries the action input and the side channel as an XPC UUID")
    func streamInput() throws {
        let channel = UUID()
        let input = try IOSXPCDictionary(IOSCoreDeviceWire.streamInput(sideChannel: channel), path: "input")
        let proxy = try input.dictionary("streamProxy")
        let raw = try proxy.value("sideChannel")
        #expect(xpc_get_type(raw) == XPC_TYPE_UUID)
        let bytes = try #require(xpc_uuid_get_bytes(raw))
        #expect(UUID(uuid: UnsafeRawPointer(bytes).load(as: uuid_t.self)) == channel)
        #expect(xpc_get_type(try input.value("actualInput")) == XPC_TYPE_DICTIONARY)
    }

    @Test("A provider error wins over output and names domain and code")
    func providerError() throws {
        let error = xpcDictionary([
            "domain": xpc_string_create("com.apple.dt.CoreDeviceError"),
            "code": xpc_int64_create(1000),
        ])
        let reply = xpcDictionary(["CoreDevice.error": error, "CoreDevice.output": xpcDictionary([:])])

        let thrown = try #require(throws: TrailError.self) {
            try IOSCoreDeviceWire.output(of: reply, action: "a")
        }
        #expect(thrown.code == .deviceNotReady)
        #expect(thrown.details.contains(.init(key: "domain", value: "com.apple.dt.CoreDeviceError")))
        #expect(thrown.details.contains(.init(key: "code", value: "1000")))
    }

    @Test("A reply without output is a protocol mismatch naming the field")
    func missingOutput() throws {
        let thrown = try #require(throws: TrailError.self) {
            try IOSCoreDeviceWire.output(of: xpcDictionary([:]), action: "a")
        }
        #expect(thrown.code == .protocolMismatch)
        #expect(thrown.details.contains(.init(key: "field", value: "reply.CoreDevice.output")))
    }

    // MARK: Display report

    @Test("The Xcode 27.2 iPhone Duo report decodes with screen IDs from displayId")
    func duoReport() throws {
        let report = try IOSCoreDeviceDisplayInfo.report(reply: duoReply(), screenMap: duoScreenMap)

        #expect(report.displays.count == 5)
        let cover = try #require(report.display(screenID: 1))
        #expect(cover.name == "LCD")
        #expect(cover.isActive == true)
        #expect(cover.backlight == .activeOn)
        #expect(cover.isPrimary)
        #expect(cover.isIntegrated)
        #expect(cover.bounds == CGRect(x: 0, y: 0, width: 1398, height: 2034))
        #expect(cover.pointScale == 3)
        let inner = try #require(report.display(screenID: 3))
        #expect(inner.name == "LCD-1")
        #expect(inner.rotation == .rot90)
        #expect(report.integrated.map(\.name) == ["LCD", "LCD-1"])
        #expect(report.layout == .activity(active: [cover]))
    }

    @Test("Without displayId the device type's display list supplies the screen ID")
    func screenIDFromMap() throws {
        let report = try IOSCoreDeviceDisplayInfo.report(
            reply: duoReply(includeDisplayID: false),
            screenMap: duoScreenMap
        )
        #expect(report.display(screenID: 3)?.name == "LCD-1")
        let unmapped = try IOSCoreDeviceDisplayInfo.report(reply: duoReply(includeDisplayID: false), screenMap: nil)
        #expect(unmapped.displays.allSatisfy { $0.screenID == nil })
    }

    @Test("A displayId that contradicts the device type's display list is refused")
    func screenIDConflict() throws {
        let map = IOSCoreDeviceScreenMap(screenIDsByName: ["LCD": 3, "LCD-1": 1])
        let thrown = try #require(throws: TrailError.self) {
            try IOSCoreDeviceDisplayInfo.report(reply: duoReply(), screenMap: map)
        }
        #expect(thrown.code == .protocolMismatch)
    }

    @Test("The display list is read from SimDeviceType capabilities")
    func screenMapFromCapabilities() throws {
        let capabilities: [String: Any] = ["capabilities": ["displays": [
            ["screenID": 1, "displayName": "LCD", "displayType": "integrated"],
            ["screenID": 3, "displayName": "LCD-1", "displayType": "integrated"],
            ["screenID": 2, "displayName": "TVOut", "displayType": "tvOut"],
        ]]]
        #expect(try IOSCoreDeviceScreenMap(capabilities: capabilities).screenIDsByName == ["LCD": 1, "LCD-1": 3, "TVOut": 2])
        // Measured iPhone Duo capabilities.plist panel shapes (Xcode 27.2).
        let duo: [String: Any] = ["capabilities": ["displays": [
            ["screenID": 1, "displayName": "LCD", "displayType": "integrated",
             "width": 1398, "height": 2034, "scale": 3, "nativeRotation": 0],
            ["screenID": 3, "displayName": "LCD-1", "displayType": "integrated",
             "width": 2007, "height": 2853, "scale": 3, "nativeRotation": 270],
            ["screenID": 2, "displayName": "TVOut", "displayType": "tvOut",
             "width": 720, "height": 480, "scale": 1],
        ]]]
        let panels = try IOSCoreDeviceScreenMap(capabilities: duo).integratedPanels
        #expect(panels.keys.sorted() == [1, 3])
        #expect(panels[1]?.nativePixelSize == (try ScreenPixelSize(width: 1398, height: 2034)))
        #expect(panels[1]?.nativeQuarterTurns == 0)
        #expect(panels[3]?.nativeQuarterTurns == 1)
        #expect(panels[3]?.scale == 3)
        #expect(try IOSCoreDeviceScreenMap(capabilities: capabilities).integratedPanels.isEmpty)
        #expect(throws: TrailError.self) { try IOSCoreDeviceScreenMap(capabilities: ["capabilities": [:]]) }
    }

    @Test("Malformed reports are refused", arguments: DisplayDefect.allCases)
    func malformedReports(defect: DisplayDefect) throws {
        let thrown = try #require(throws: TrailError.self) {
            try IOSCoreDeviceDisplayInfo.report(reply: duoReply(defect: defect), screenMap: duoScreenMap)
        }
        #expect(thrown.code == .protocolMismatch)
    }

    @Test("A report with no activity evidence is legacy; backlight alone names the active panel")
    func legacyAndBacklightOnly() throws {
        let legacy = try IOSCoreDeviceDisplayInfo.report(
            reply: duoReply(includeActivity: false, backlight: { _ in "unknown" }),
            screenMap: duoScreenMap
        )
        #expect(legacy.layout == .legacy)

        let backlightOnly = try IOSCoreDeviceDisplayInfo.report(
            reply: duoReply(includeActivity: false, backlight: { $0 == "LCD-1" ? "activeOn" : "off" }),
            screenMap: duoScreenMap
        )
        #expect(backlightOnly.layout == .activity(active: [try #require(backlightOnly.display(screenID: 3))]))
    }

    @Test("A pushed displayinfoupdates event yields its reports; another side channel is refused")
    func pushedDisplayEvent() throws {
        let channel = UUID()
        let output = try #require(xpc_dictionary_get_value(duoReply(), "CoreDevice.output"))
        let event = xpcPushed(channel: channel, elements: [output, output])

        let elements = try IOSCoreDeviceWire.pushedElements(of: event, sideChannel: channel)
        #expect(elements.count == 2)
        let report = try IOSCoreDeviceDisplayInfo.report(
            output: IOSXPCDictionary(elements[0], path: "e"),
            screenMap: duoScreenMap
        )
        #expect(report.display(screenID: 1)?.isActive == true)
        #expect(throws: TrailError.self) {
            try IOSCoreDeviceWire.pushedElements(of: event, sideChannel: UUID())
        }
    }

    // MARK: Motion

    @Test("Motion capabilities default an unmentioned capability to unsupported")
    func motionCapabilities() throws {
        let reply = xpcDictionary(["CoreDevice.output": xpcDictionary(["hingeAngle": xpc_bool_create(true)])])
        #expect(try IOSCoreDeviceMotion.capabilities(reply: reply) == .init(hingeAngle: true, deviceMotionState: false))
    }

    @Test("The hinge stream asks for 0.1 degree changes every 100 ms in attoseconds")
    func hingeStreamInput() throws {
        let input = try IOSXPCDictionary(IOSCoreDeviceMotion.hingeStreamInput(sideChannel: UUID()), path: "input")
        let actual = try input.dictionary("actualInput")
        let threshold = try actual.dictionary("changeThreshold")
        #expect(try threshold.double("value") == 0.1)
        #expect(try threshold.dictionary("unit").string("symbol") == "°")
        #expect(try threshold.dictionary("unit").dictionary("converter").double("coefficient") == 1)
        let interval = try actual.array("updateInterval")
        #expect(interval.count == 2)
        #expect(xpc_get_type(interval[0]) == XPC_TYPE_INT64 && xpc_int64_get_value(interval[0]) == 0)
        #expect(xpc_get_type(interval[1]) == XPC_TYPE_UINT64)
        #expect(xpc_uint64_get_value(interval[1]) == 100_000_000_000_000_000)
    }

    @Test("Hinge samples keep valid angles oldest first and skip invalid ones")
    func hingeSamples() throws {
        let channel = UUID()
        let event = xpcPushed(channel: channel, elements: [
            hingeSample(valid: true, timestamp: 12, degrees: 130),
            hingeSample(valid: false, timestamp: 13, degrees: 999),
            hingeSample(valid: true, timestamp: 11, degrees: 3),
        ])
        let samples = try IOSCoreDeviceMotion.hingeSamples(event: event, sideChannel: channel, now: 20)
        #expect(samples == [.init(degrees: 3, uptime: 11), .init(degrees: 130, uptime: 12)])
    }

    @Test("A hinge sample from the future, out of range or not in degrees is refused")
    func malformedHingeSamples() {
        let channel = UUID()
        for sample in [
            hingeSample(valid: true, timestamp: 30, degrees: 10),
            hingeSample(valid: true, timestamp: 1, degrees: 181),
            hingeSample(valid: true, timestamp: 1, degrees: 10, symbol: "rad"),
        ] {
            #expect(throws: TrailError.self) {
                try IOSCoreDeviceMotion.hingeSamples(
                    event: xpcPushed(channel: channel, elements: [sample]),
                    sideChannel: channel,
                    now: 20
                )
            }
        }
    }

    @Test("Motion state reads the physical orientation, oldest first (measured iPhone Duo pushes)")
    func motionStateSamples() throws {
        let channel = UUID()
        let event = xpcPushed(channel: channel, elements: [
            motionState(timestamp: 21, orientation: 1, nonFlat: 1, locked: 0),
            motionState(timestamp: 20, orientation: 3, nonFlat: 2, locked: 0),
            motionState(timestamp: 22, orientation: 5, nonFlat: 4, locked: 1),
        ])
        let samples = try IOSCoreDeviceMotion.motionStateSamples(event: event, sideChannel: channel)
        #expect(samples == [
            .init(orientation: .landscapeLeft, nonFlatOrientation: .portraitUpsideDown, orientationLocked: false, uptime: 20),
            .init(orientation: .portrait, nonFlatOrientation: .portrait, orientationLocked: false, uptime: 21),
            .init(orientation: .faceUp, nonFlatOrientation: .landscapeRight, orientationLocked: true, uptime: 22),
        ])
        #expect(IOSCoreDeviceMotion.orientation(0) == .unknown)
        #expect(IOSCoreDeviceMotion.orientation(6) == .faceDown)
    }

    // MARK: Fixtures

    enum DisplayDefect: CaseIterable, Sendable {
        case notCurrent
        case duplicateIdentity
        case emptyIdentity
        case partialActivity
        case unknownBacklight
        case unknownRotation
        case zeroScale
        case negativeBounds
        case nonFiniteBounds
        case twoTypes
        case activeWithEmptyBounds
        case activityNotBoolean
    }

    private var duoScreenMap: IOSCoreDeviceScreenMap {
        IOSCoreDeviceScreenMap(screenIDsByName: ["LCD": 1, "TVOut": 2, "LCD-1": 3, "Wireless": 4, "Resizable": 5])
    }

    /// The live Duo report (closed, cover active), trimmed to the fields Trail reads.
    private func duoReply(
        includeDisplayID: Bool = true,
        includeActivity: Bool = true,
        backlight: (String) -> String? = { $0 == "LCD" || $0 == "LCD-1" ? "activeOn" : "off" },
        defect: DisplayDefect? = nil
    ) -> xpc_object_t {
        let specs: [(name: String, id: UInt64, type: String, active: Bool, rotation: String)] = [
            ("LCD", 1, "integrated", true, "rot0"),
            ("TVOut", 2, "tvOut", false, "rot0"),
            ("LCD-1", 3, "integrated", false, "rot90"),
            ("Wireless", 4, "carPlay", false, "rot0"),
            ("Resizable", 5, "scene", false, "rot0"),
        ]
        var displays: [xpc_object_t] = []
        for (index, spec) in specs.enumerated() {
            var fields: [String: xpc_object_t] = [
                "uniqueId": xpc_string_create("UID-\(spec.name)"),
                "name": xpc_string_create(spec.name),
                "primary": xpc_bool_create(index == 0),
                "pointScale": xpc_int64_create(3),
                "currentOrientation": xpc_string_create(spec.rotation),
                "type": xpcDictionary([spec.type: xpcDictionary([:])]),
                "bounds": xpcRect(0, 0, 1398, 2034),
            ]
            if includeDisplayID { fields["displayId"] = xpc_uint64_create(spec.id) }
            if includeActivity { fields["active"] = xpc_bool_create(spec.active) }
            if let state = backlight(spec.name) { fields["backlightState"] = xpc_string_create(state) }
            if index == 0 {
                switch defect {
                case .duplicateIdentity: fields["uniqueId"] = xpc_string_create("UID-TVOut")
                case .emptyIdentity: fields["uniqueId"] = xpc_string_create("")
                case .partialActivity: fields["active"] = nil
                case .unknownBacklight: fields["backlightState"] = xpc_string_create("glowing")
                case .unknownRotation: fields["currentOrientation"] = xpc_string_create("rot45")
                case .zeroScale: fields["pointScale"] = xpc_int64_create(0)
                case .negativeBounds: fields["bounds"] = xpcRect(0, 0, -1, 2034)
                case .nonFiniteBounds: fields["bounds"] = xpcRect(0, .nan, 1398, 2034)
                case .twoTypes: fields["type"] = xpcDictionary(["integrated": xpcDictionary([:]), "tvOut": xpcDictionary([:])])
                case .activeWithEmptyBounds: fields["bounds"] = xpcRect(0, 0, 0, 0)
                case .activityNotBoolean: fields["active"] = xpc_string_create("yes")
                case .notCurrent, nil: break
                }
            }
            displays.append(xpcDictionary(fields))
        }
        let output = xpcDictionary([
            "current": xpc_bool_create(defect != .notCurrent),
            "displays": xpcArray(displays),
        ])
        return xpcDictionary(["CoreDevice.output": output])
    }

    private func motionState(timestamp: Double, orientation: Int64, nonFlat: Int64, locked: Int64) -> xpc_object_t {
        xpcDictionary([
            "timestamp": xpc_double_create(timestamp),
            "properties": xpcDictionary([
                "propertyA": xpcDictionary(["int": xpc_int64_create(orientation)]),
                "propertyB": xpcDictionary(["int": xpc_int64_create(nonFlat)]),
                "propertyC": xpcDictionary(["int": xpc_int64_create(locked)]),
            ]),
        ])
    }

    private func hingeSample(valid: Bool, timestamp: Double, degrees: Double, symbol: String = "°") -> xpc_object_t {
        xpcDictionary([
            "isAngleValid": xpc_bool_create(valid),
            "timestamp": xpc_double_create(timestamp),
            "angle": xpcDictionary([
                "value": xpc_double_create(degrees),
                "unit": xpcDictionary([
                    "symbol": xpc_string_create(symbol),
                    "converter": xpcDictionary(["coefficient": xpc_double_create(1), "constant": xpc_double_create(0)]),
                ]),
            ]),
        ])
    }
}

// MARK: XPC builders shared by the CoreDevice suites

func xpcDictionary(_ fields: [String: xpc_object_t]) -> xpc_object_t {
    let dictionary = xpc_dictionary_create(nil, nil, 0)
    for (key, value) in fields {
        xpc_dictionary_set_value(dictionary, key, value)
    }
    return dictionary
}

func xpcArray(_ values: [xpc_object_t]) -> xpc_object_t {
    let array = xpc_array_create(nil, 0)
    for value in values {
        xpc_array_append_value(array, value)
    }
    return array
}

func xpcRect(_ x: Double, _ y: Double, _ width: Double, _ height: Double) -> xpc_object_t {
    xpcArray([
        xpcArray([xpc_double_create(x), xpc_double_create(y)]),
        xpcArray([xpc_double_create(width), xpc_double_create(height)]),
    ])
}

func xpcPushed(channel: UUID, elements: [xpc_object_t]) -> xpc_object_t {
    xpcDictionary([
        IOSCoreDeviceWire.sideChannelKey: xpc_string_create(channel.uuidString),
        IOSCoreDeviceWire.sideChannelStatusKey: xpcDictionary(["pushing": xpcDictionary(["elements": xpcArray(elements)])]),
    ])
}
