import Foundation
import TrailAndroidShared
import TrailRuntime

/// One built-in panel of an Android device, by its physical identity.
///
/// `physicalID` is the SurfaceFlinger display id (`local:<id>`, what `screencap -d` takes) and
/// `port` its hardware composer port (the low byte of the id). Both are fixed for the life of the
/// device; the LOGICAL display id of a panel that is off changes on every panel swap and is never
/// an identity.
struct AndroidBuiltInPanel: Sendable, Hashable {
    let physicalID: UInt64
    let port: Int
    /// The panel's natural (unrotated) pixel buffer.
    let nativePixelSize: ScreenPixelSize

    var area: Int { nativePixelSize.width * nativePixelSize.height }
}

/// Logical display 0 as the guest drives it: always the lit panel on a foldable.
struct AndroidDefaultDisplay: Sendable, Hashable {
    let physicalID: UInt64
    /// `Surface.ROTATION_*` of the interface, 0...3.
    let rotation: Int
    /// The rotated (upright) real size.
    let realPixelSize: ScreenPixelSize
}

/// What `dumpsys display` says about the panels and the lit one.
struct AndroidDisplaySnapshot: Sendable, Hashable {
    /// Every `type INTERNAL` display device (a Pixel Fold lists two; a phone, or a generic foldable
    /// profile that only crops on the host, lists one).
    let builtInPanels: [AndroidBuiltInPanel]
    let defaultDisplay: AndroidDefaultDisplay?
    /// `mDeviceState` of the display manager: the device state whose layout it applied.
    let displayManagerDeviceState: Int?

    static func parse(dumpsysDisplay output: String) -> AndroidDisplaySnapshot {
        var panels: [AndroidBuiltInPanel] = []
        var defaultPhysicalID: UInt64?
        var defaultInfo: (rotation: Int, real: ScreenPixelSize)?
        var deviceState: Int?
        var inDefaultDisplay = false
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("DisplayDeviceInfo{"), let panel = builtInPanel(line) {
                if !panels.contains(where: { $0.physicalID == panel.physicalID }) {
                    panels.append(panel)
                }
                continue
            }
            if line.hasPrefix("Display "), line.hasSuffix(":") {
                inDefaultDisplay = line == "Display 0:"
                continue
            }
            if deviceState == nil, line.hasPrefix("mDeviceState="),
               let value = Int(line.dropFirst("mDeviceState=".count))
            {
                deviceState = value
                continue
            }
            guard inDefaultDisplay else { continue }
            if line.hasPrefix("mPrimaryDisplayDevice="),
               let marker = line.range(of: "(local:", options: .backwards)
            {
                defaultPhysicalID = UInt64(line[marker.upperBound...].prefix(while: \.isNumber))
            } else if line.hasPrefix("mOverrideDisplayInfo=DisplayInfo{") || (
                defaultInfo == nil && line.hasPrefix("mBaseDisplayInfo=DisplayInfo{")
            ) {
                // The window manager's override (rotation applied) wins over the base info.
                if let info = displayInfo(line) { defaultInfo = info }
            }
        }
        let defaultDisplay: AndroidDefaultDisplay? = if let defaultPhysicalID, let defaultInfo {
            AndroidDefaultDisplay(
                physicalID: defaultPhysicalID,
                rotation: defaultInfo.rotation,
                realPixelSize: defaultInfo.real
            )
        } else {
            nil
        }
        return AndroidDisplaySnapshot(
            builtInPanels: panels,
            defaultDisplay: defaultDisplay,
            displayManagerDeviceState: deviceState
        )
    }

    private static func builtInPanel(_ line: String) -> AndroidBuiltInPanel? {
        guard line.contains(", type INTERNAL"),
              let id = firstMatch(#"uniqueId="local:(\d+)""#, in: line).flatMap({ UInt64($0[0]) }),
              let size = firstMatch(#"", (\d+) x (\d+), "#, in: line),
              let width = Int(size[0]), let height = Int(size[1]),
              let native = try? ScreenPixelSize(width: width, height: height)
        else { return nil }
        let port = firstMatch(#"address \{port=(\d+)"#, in: line).flatMap { Int($0[0]) }
            ?? Int(id & 0xFF)
        return AndroidBuiltInPanel(physicalID: id, port: port, nativePixelSize: native)
    }

    private static func displayInfo(_ line: String) -> (rotation: Int, real: ScreenPixelSize)? {
        guard let real = firstMatch(#"real (\d+) x (\d+)"#, in: line),
              let width = Int(real[0]), let height = Int(real[1]),
              let size = try? ScreenPixelSize(width: width, height: height),
              let rotation = firstMatch(#", rotation (\d), "#, in: line).flatMap({ Int($0[0]) }),
              (0 ... 3).contains(rotation)
        else { return nil }
        return (rotation, size)
    }

    static func firstMatch(_ pattern: String, in text: String) -> [String]? {
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1
        else { return nil }
        return (1 ..< match.numberOfRanges).compactMap { index in
            Range(match.range(at: index), in: text).map { String(text[$0]) }
        }
    }
}

/// The guest's committed device state (`cmd device_state state`): `CLOSED`, `HALF_OPENED`,
/// `OPENED`, `REAR_DISPLAY_MODE`, … A state the guest was told to take (`cmd device_state state
/// N`, an app's request) moves the lit panel without moving the Emulator's hinge.
struct AndroidCommittedDeviceState: Sendable, Hashable {
    let identifier: Int
    let name: String

    /// `Committed state: DeviceState{identifier=0, name='CLOSED', …}`.
    static func parse(_ output: String) -> AndroidCommittedDeviceState? {
        guard let line = output.split(whereSeparator: \.isNewline)
            .first(where: { $0.contains("Committed state:") }),
            let match = AndroidDisplaySnapshot.firstMatch(
                #"identifier=(\d+), name='([A-Z0-9_]+)'"#,
                in: String(line)
            ),
            match.count == 2, let identifier = Int(match[0])
        else { return nil }
        return AndroidCommittedDeviceState(identifier: identifier, name: match[1])
    }
}

enum AndroidFoldPanel: String, Sendable, Hashable {
    case cover
    case inner

    var posture: DevicePosture { self == .cover ? .folded : .unfolded }

    init(_ posture: DevicePosture) {
        self = posture == .folded ? .cover : .inner
    }
}

/// The two panels of a real two-panel Android foldable (Pixel Fold family), read once per
/// Session from the guest. The cover is the smaller panel (a book foldable's outer screen).
///
/// Generic foldable profiles (`7.6in Foldable`, `8in Foldable`, …) have one built-in display and
/// only crop it on the host: they get no layout, so they never get the fold capability.
struct AndroidFoldPanelLayout: Sendable, Hashable {
    let inner: AndroidBuiltInPanel
    let cover: AndroidBuiltInPanel

    init(inner: AndroidBuiltInPanel, cover: AndroidBuiltInPanel) {
        self.inner = inner
        self.cover = cover
    }

    /// nil unless the guest lists exactly two built-in panels of different sizes.
    init?(snapshot: AndroidDisplaySnapshot) {
        let panels = snapshot.builtInPanels
        guard panels.count == 2, panels[0].area != panels[1].area else { return nil }
        let sorted = panels.sorted { $0.area < $1.area }
        cover = sorted[0]
        inner = sorted[1]
    }

    var panelCount: Int { 2 }

    func panel(physicalID: UInt64) -> AndroidFoldPanel? {
        switch physicalID {
        case inner.physicalID: .inner
        case cover.physicalID: .cover
        default: nil
        }
    }

    func builtIn(_ panel: AndroidFoldPanel) -> AndroidBuiltInPanel {
        panel == .cover ? cover : inner
    }

    /// The lit panel's display: its hardware composer port as the identity (stable, small, the
    /// address the guest's own display layout uses), the panel's natural buffer and the clockwise
    /// quarter turns that bring it upright.
    func display(for panel: AndroidFoldPanel, rotation: Int) throws -> ScreenDisplay {
        let builtIn = builtIn(panel)
        return try ScreenDisplay(
            identifier: builtIn.port,
            panelCount: panelCount,
            posture: panel.posture,
            nativePixelSize: builtIn.nativePixelSize,
            contentRotation: AndroidSingleDisplay.contentRotation(surfaceRotation: rotation)
        )
    }
}

/// The hinge angles at which an Android foldable lights each panel. The guest switches panels
/// with hysteresis (measured on `pixel_9_pro_fold`, API 36: the cover lights below ~30° closing,
/// the inner panel above ~35° opening); in between, either panel is the right one.
struct AndroidFoldHingeRanges: Sendable, Hashable {
    var coverLitBelowDegrees = 25.0
    var innerLitAboveDegrees = 40.0

    /// The panel the guest must light at `degrees`, nil inside the hysteresis band.
    func expectedPanel(atDegrees degrees: Double) -> AndroidFoldPanel? {
        if degrees < coverLitBelowDegrees { return .cover }
        if degrees > innerLitAboveDegrees { return .inner }
        return nil
    }

    /// A pose is reachable when the guest lights the pose's panel at the pose's angle. A cover-lit
    /// half-open pose (`tent`, 50°) is not: Android lights the inner panel from ~35° to 180°.
    func reaches(_ pose: DevicePose) -> Bool {
        let preset = pose.preset
        return expectedPanel(atDegrees: preset.hingeAngleDegrees).map { $0.posture == preset.litPanel } ?? true
    }
}

extension DevicePhysicalOrientation {
    /// The held orientation the Emulator's physical model rotation stands for, nil when the device
    /// is tilted out of the screen plane (flat, or in between) and the z turn says nothing.
    /// z turns the device in the screen plane, counter-clockwise for positive degrees: z=90 is the
    /// top turned left (`landscapeLeft`), which the guest answers with `ROTATION_90`.
    static func androidEmulator(rotationX x: Double, y: Double, z: Double) -> DevicePhysicalOrientation? {
        guard x.isFinite, y.isFinite, z.isFinite, abs(normalized(x)) < 45, abs(normalized(y)) < 45 else {
            return nil
        }
        switch normalized(z) {
        case -45 ..< 45: return .portrait
        case 45 ..< 135: return .landscapeLeft
        case -135 ..< -45: return .landscapeRight
        default: return .portraitUpsideDown
        }
    }

    /// The model z rotation that holds the device this way.
    var androidEmulatorZDegrees: Double? {
        switch self {
        case .portrait: 0
        case .landscapeLeft: 90
        case .portraitUpsideDown: 180
        case .landscapeRight: -90
        case .faceUp, .faceDown, .unknown: nil
        }
    }

    /// Degrees in -180..<180.
    private static func normalized(_ degrees: Double) -> Double {
        var value = degrees.truncatingRemainder(dividingBy: 360)
        if value >= 180 { value -= 360 }
        if value < -180 { value += 360 }
        return value
    }
}
