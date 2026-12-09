import TrailRuntime

/// How a single-display device is turned, as the host sees it: CoreDevice
/// reports the interface's rotation, and the orientation Trail last held the device in is the only
/// host-side witness of a turn the interface refused (an app locked to portrait, upside down on
/// an iPhone).
struct IOSSingleDisplayTurn: Sendable, Equatable {
    /// Clockwise quarter turns that bring the native buffer upright (CoreDevice `rot90` = 1).
    var interfaceTurns: Int?
    var screenID: Int?
    /// Set by a turn Trail sent; dropped once the interface turns somewhere it does not stand for
    /// (the device was turned elsewhere, Device Hub or the guest).
    var held: DevicePhysicalOrientation?

    /// A new interface rotation: a held orientation it contradicts is stale.
    mutating func reported(interfaceTurns turns: Int, screenID: Int?) {
        let previous = interfaceTurns
        interfaceTurns = turns
        self.screenID = screenID
        if let held, previous != nil, Self.interfaceTurns(for: held) != turns { self.held = nil }
    }

    /// The physical orientation: held, else the one the interface stands for.
    var physicalOrientation: DevicePhysicalOrientation? {
        held ?? interfaceTurns.map(Self.orientation(forInterfaceTurns:))
    }

    /// `geometry` (the host seed, portrait) turned to the reported interface rotation, with the
    /// physical orientation; a geometry that already carries the guest's reading keeps it.
    func applied(to geometry: ScreenGeometry) throws -> ScreenGeometry {
        let physical = geometry.devicePhysicalOrientation ?? physicalOrientation
        guard geometry.display == nil, let turns = interfaceTurns, let native = geometry.pixelSize else {
            guard physical != geometry.devicePhysicalOrientation else { return geometry }
            return try ScreenGeometry(
                viewportInScreenPoints: geometry.viewportInScreenPoints,
                pixelSize: geometry.pixelSize,
                scale: geometry.scale,
                devicePhysicalOrientation: physical,
                display: geometry.display
            )
        }
        let upright = try turns % 2 == 1
            ? ScreenPixelSize(width: native.height, height: native.width)
            : native
        return try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(
                x: 0,
                y: 0,
                width: Double(upright.width) / geometry.scale,
                height: Double(upright.height) / geometry.scale
            ),
            pixelSize: upright,
            scale: geometry.scale,
            devicePhysicalOrientation: physical,
            display: ScreenDisplay(
                identifier: screenID ?? 1,
                panelCount: 1,
                posture: nil,
                nativePixelSize: native,
                contentRotation: turns
            )
        )
    }

    static func interfaceTurns(_ rotation: IOSCoreDeviceDisplayRotation) -> Int {
        switch rotation {
        case .rot0: 0
        case .rot90: 1
        case .rot180: 2
        case .rot270: 3
        }
    }

    /// Measured on iPhone 18 Pro (Xcode 27.2): held landscape-right the interface reads `rot90`,
    /// landscape-left `rot270`.
    static func orientation(forInterfaceTurns turns: Int) -> DevicePhysicalOrientation {
        switch turns {
        case 1: .landscapeRight
        case 2: .portraitUpsideDown
        case 3: .landscapeLeft
        default: .portrait
        }
    }

    static func interfaceTurns(for orientation: DevicePhysicalOrientation) -> Int? {
        switch orientation {
        case .portrait: 0
        case .landscapeRight: 1
        case .portraitUpsideDown: 2
        case .landscapeLeft: 3
        case .faceUp, .faceDown, .unknown: nil
        }
    }
}
