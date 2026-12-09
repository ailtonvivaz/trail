import CoreGraphics
import Foundation
import TrailRuntime
import XPC

/// The rotation CoreDevice reports for a display, relative to its native orientation.
enum IOSCoreDeviceDisplayRotation: String, Sendable, Equatable {
    case rot0
    case rot90
    case rot180
    case rot270
}

/// Backlight state CoreDevice reports per display. `inactiveOn` is a panel whose backlight is on
/// while it shows no layout; only `activeOn`/`activeDimmed` light content.
enum IOSCoreDeviceBacklight: String, Sendable, Equatable {
    case activeOn
    case activeDimmed
    case inactiveOn
    case off
    case unknown

    var isLit: Bool { self == .activeOn || self == .activeDimmed }
}

/// One display as `displayinfo` reports it, validated.
struct IOSCoreDeviceDisplay: Sendable, Equatable {
    /// `uniqueId`; equals the universal HID service's `displayUUID` for the same panel.
    let uniqueID: String
    /// `LCD`, `LCD-1`, `TVOut`, …: the `displayName` of the device type's `capabilities.plist`.
    let name: String
    /// The device type's `screenID` (iPhone Duo: cover `1`, inner `3`), from the report's
    /// `displayId` and/or the device type's display list.
    let screenID: Int?
    /// Layout activity. Nil on runtimes that do not report it.
    let isActive: Bool?
    let backlight: IOSCoreDeviceBacklight?
    let isPrimary: Bool
    let isIntegrated: Bool
    /// Pixels, in the display's native orientation.
    let bounds: CGRect
    let pointScale: Int
    let rotation: IOSCoreDeviceDisplayRotation
}

/// One validated `displayinfo` report (a read, or one push of `displayinfoupdates`).
struct IOSCoreDeviceDisplayReport: Sendable, Equatable {
    /// How the report can be used.
    ///
    /// idb reads "an inactive layout still lit" as mid-transition; on Xcode 27.2 the iPhone Duo
    /// keeps the inactive panel's backlight `activeOn` indefinitely at rest (closed, 0°, inner
    /// `active=false backlight=activeOn` for seconds), so a lit inactive panel is not a transition
    /// signal here. Transitions are the settle machine's business (`IOSLitPanelSettle`).
    enum Layout: Sendable, Equatable {
        /// Activity evidence exists; `active` lists the integrated panels showing layout.
        case activity(active: [IOSCoreDeviceDisplay])
        /// No display carries activity evidence (no `active`, backlight absent or `unknown`).
        case legacy
    }

    let displays: [IOSCoreDeviceDisplay]

    var integrated: [IOSCoreDeviceDisplay] { displays.filter(\.isIntegrated) }

    var layout: Layout {
        if displays.contains(where: { $0.isActive != nil }) {
            return .activity(active: integrated.filter { $0.isActive == true })
        }
        // Without layout activity the lit backlight is the only evidence of the active panel.
        guard displays.contains(where: { ($0.backlight ?? .unknown) != .unknown }) else { return .legacy }
        return .activity(active: integrated.filter { $0.backlight?.isLit == true })
    }

    func display(screenID: Int) -> IOSCoreDeviceDisplay? {
        displays.first { $0.screenID == screenID }
    }
}

/// One integrated panel as the device type declares it (`capabilities.plist` `displays[]`).
struct IOSIntegratedPanelSpec: Sendable, Equatable {
    let screenID: Int
    /// The panel's native (digitizer) buffer, in pixels.
    let nativePixelSize: ScreenPixelSize
    let scale: Double
    /// Clockwise quarter turns from the panel's native buffer to the device's natural portrait
    /// (`nativeRotation`, degrees counter-clockwise: iPhone Duo's inner panel is 270 → 1).
    let nativeQuarterTurns: Int
}

/// The device type's display list (`capabilities.plist` `displays[]`): `displayName` → `screenID`,
/// and the integrated panels' native shape.
struct IOSCoreDeviceScreenMap: Sendable, Equatable {
    let screenIDsByName: [String: Int]
    /// Integrated panels by `screenID`.
    let integratedPanels: [Int: IOSIntegratedPanelSpec]

    init(screenIDsByName: [String: Int], integratedPanels: [Int: IOSIntegratedPanelSpec] = [:]) {
        self.screenIDsByName = screenIDsByName
        self.integratedPanels = integratedPanels
    }

    /// Reads `SimDeviceType.capabilities` (the parsed `capabilities.plist`).
    init(capabilities: Any?) throws {
        guard let root = capabilities as? [String: Any],
              let inner = root["capabilities"] as? [String: Any],
              let displays = inner["displays"] as? [[String: Any]]
        else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "CoreSimulator does not expose the Simulator display list."
            )
        }
        var map: [String: Int] = [:]
        var panels: [Int: IOSIntegratedPanelSpec] = [:]
        for display in displays {
            guard let name = display["displayName"] as? String,
                  let screenID = (display["screenID"] as? NSNumber)?.intValue
            else { continue }
            guard map.updateValue(screenID, forKey: name) == nil else {
                throw TrailError(
                    code: .capabilityUnavailable,
                    message: "The Simulator display list names one display twice.",
                    details: [.init(key: "displayName", value: name)]
                )
            }
            guard display["displayType"] as? String == "integrated" else { continue }
            panels[screenID] = Self.panel(display, screenID: screenID)
        }
        screenIDsByName = map
        integratedPanels = panels
    }

    /// The integrated panel whose native buffer matches `size` in either orientation (within the
    /// framebuffer source's 2-pixel tolerance). Nil when none or more than one matches.
    func screenID(matchingNativePixelSize size: ScreenPixelSize) -> Int? {
        func close(_ a: Int, _ b: Int) -> Bool {
            abs(a - b) <= IOSSimulatorFramebufferSource.panelSizeTolerance
        }
        let matching = integratedPanels.values.filter { spec in
            let native = spec.nativePixelSize
            return (close(size.width, native.width) && close(size.height, native.height))
                || (close(size.width, native.height) && close(size.height, native.width))
        }
        return matching.count == 1 ? matching[0].screenID : nil
    }

    /// `nil` for a panel whose shape is not fully declared; the lit-panel geometry of such a
    /// panel then fails where it is needed, with its screen ID.
    private static func panel(_ display: [String: Any], screenID: Int) -> IOSIntegratedPanelSpec? {
        guard let width = (display["width"] as? NSNumber)?.intValue,
              let height = (display["height"] as? NSNumber)?.intValue,
              let nativeSize = try? ScreenPixelSize(width: width, height: height),
              let scale = (display["scale"] as? NSNumber)?.doubleValue,
              scale.isFinite, scale > 0
        else { return nil }
        let degrees = (display["nativeRotation"] as? NSNumber)?.intValue ?? 0
        guard degrees % 90 == 0 else { return nil }
        return IOSIntegratedPanelSpec(
            screenID: screenID,
            nativePixelSize: nativeSize,
            scale: scale,
            nativeQuarterTurns: ((360 - degrees % 360) / 90 + 4) % 4
        )
    }
}

/// Decoding and validation of the `getdisplayinfo` feature output.
enum IOSCoreDeviceDisplayInfo {
    static let service = "com.apple.coredevice.feature.getdisplayinfo"
    static let action = "com.apple.coredevice.action.displayinfo"
    static let updatesService = "com.apple.coredevice.feature.displayinfoupdates"
    static let updatesAction = "com.apple.coredevice.action.displayinfoupdates"

    private static let maximumDisplays = 32
    private static let maximumStringLength = 1_024

    /// Decodes a `displayinfo` reply (the CoreDevice envelope around the output).
    static func report(reply: xpc_object_t, screenMap: IOSCoreDeviceScreenMap?) throws -> IOSCoreDeviceDisplayReport {
        try report(output: IOSCoreDeviceWire.output(of: reply, action: action), screenMap: screenMap)
    }

    /// Decodes one output dictionary, as a read returns it or a push of `displayinfoupdates`
    /// carries it.
    static func report(output: IOSXPCDictionary, screenMap: IOSCoreDeviceScreenMap?) throws -> IOSCoreDeviceDisplayReport {
        guard try output.bool("current") else {
            throw IOSXPCDictionary.malformed("\(output.path).current", "is false")
        }
        let records = try output.array("displays")
        guard records.count <= maximumDisplays else {
            throw IOSXPCDictionary.malformed("\(output.path).displays", "lists too many displays")
        }
        var identities: Set<String> = []
        var displays: [IOSCoreDeviceDisplay] = []
        for (index, record) in records.enumerated() {
            let display = try display(
                IOSXPCDictionary(record, path: "\(output.path).displays[\(index)]"),
                screenMap: screenMap
            )
            guard identities.insert(display.uniqueID).inserted else {
                throw IOSXPCDictionary.malformed("\(output.path).displays[\(index)].uniqueId", "is duplicated")
            }
            displays.append(display)
        }
        let withActivity = displays.count { $0.isActive != nil }
        guard withActivity == 0 || withActivity == displays.count else {
            throw IOSXPCDictionary.malformed("\(output.path).displays", "reports activity for only some displays")
        }
        for display in displays where display.isActive == true && display.bounds.isEmpty {
            throw IOSXPCDictionary.malformed("\(output.path).displays", "has an active display with empty bounds")
        }
        return IOSCoreDeviceDisplayReport(displays: displays)
    }

    private static func display(
        _ record: IOSXPCDictionary,
        screenMap: IOSCoreDeviceScreenMap?
    ) throws -> IOSCoreDeviceDisplay {
        let uniqueID = try record.string("uniqueId")
        guard !uniqueID.isEmpty, uniqueID.utf8.count <= maximumStringLength else {
            throw IOSXPCDictionary.malformed("\(record.path).uniqueId", "is empty or too long")
        }
        let name = try record.string("name")
        guard name.utf8.count <= maximumStringLength else {
            throw IOSXPCDictionary.malformed("\(record.path).name", "is too long")
        }
        let pointScale = try record.integer("pointScale")
        guard pointScale > 0, let scale = Int(exactly: pointScale) else {
            throw IOSXPCDictionary.malformed("\(record.path).pointScale", "is not positive")
        }
        let type = try record.dictionary("type")
        guard xpc_dictionary_get_count(type.object) == 1 else {
            throw IOSXPCDictionary.malformed("\(record.path).type", "does not name exactly one display type")
        }
        let rotationValue = try record.string("currentOrientation")
        guard let rotation = IOSCoreDeviceDisplayRotation(rawValue: rotationValue) else {
            throw IOSXPCDictionary.malformed("\(record.path).currentOrientation", "is not a known rotation")
        }
        let backlight = try record.optionalString("backlightState").map { value in
            guard let state = IOSCoreDeviceBacklight(rawValue: value) else {
                throw IOSXPCDictionary.malformed("\(record.path).backlightState", "is not a known backlight state")
            }
            return state
        }
        return try IOSCoreDeviceDisplay(
            uniqueID: uniqueID,
            name: name,
            screenID: screenID(record, name: name, screenMap: screenMap),
            isActive: record.optionalBool("active"),
            backlight: backlight,
            isPrimary: record.bool("primary"),
            isIntegrated: type.optionalValue("integrated") != nil,
            bounds: rectangle(record.array("bounds"), path: "\(record.path).bounds"),
            pointScale: scale,
            rotation: rotation
        )
    }

    /// The report's own `displayId` (Xcode 27.2 sends the device type's `screenID` there), checked
    /// against the device type's display list when both are known; the list alone otherwise.
    private static func screenID(
        _ record: IOSXPCDictionary,
        name: String,
        screenMap: IOSCoreDeviceScreenMap?
    ) throws -> Int? {
        let reported = try record.optionalInteger("displayId").flatMap { Int(exactly: $0) }
        let listed = screenMap?.screenIDsByName[name]
        if let reported, let listed, reported != listed {
            throw IOSXPCDictionary.malformed(
                "\(record.path).displayId",
                "is \(reported) but the device type lists \(name) as screen \(listed)"
            )
        }
        return reported ?? listed
    }

    /// Bounds arrive as `[[x, y], [width, height]]`.
    private static func rectangle(_ value: [xpc_object_t], path: String) throws -> CGRect {
        guard value.count == 2 else { throw IOSXPCDictionary.malformed(path, "is not [[x, y], [w, h]]") }
        var numbers: [Double] = []
        for (index, pair) in value.enumerated() {
            guard xpc_get_type(pair) == XPC_TYPE_ARRAY, xpc_array_get_count(pair) == 2 else {
                throw IOSXPCDictionary.malformed("\(path)[\(index)]", "is not a pair")
            }
            for position in 0 ..< 2 {
                numbers.append(try IOSXPCDictionary.double(
                    xpc_array_get_value(pair, position),
                    path: "\(path)[\(index)][\(position)]"
                ))
            }
        }
        guard numbers[2] >= 0, numbers[3] >= 0 else { throw IOSXPCDictionary.malformed(path, "has a negative size") }
        return CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
    }
}
