import TrailRuntime

/// The display of an Android device with one built-in panel, as its geometry reports it.
///
/// The interface turns on its own (`Surface.ROTATION_*`), apart from how the device is held: an
/// app that keeps landscape on a device held in portrait draws sideways on the panel. The screen
/// stream and screenshots are upright either way, so the turn travels with the geometry
/// (`contentRotation`), as it does for a foldable's lit panel (`AndroidFoldPanelLayout`) and an
/// iOS Simulator (`IOSSingleDisplayTurn`). A foldable's own display replaces this one.
package enum AndroidSingleDisplay {
    /// The default logical display, the only one a single-panel device has.
    static let identifier = 0

    /// The panel's display for `upright` pixels drawn at `surfaceRotation`. `native` is the
    /// panel's own buffer when the pixels are resampled (an encoded stream is capped in size);
    /// without it the pixels are the panel's.
    static func display(
        upright: ScreenPixelSize,
        surfaceRotation: Int,
        native: ScreenPixelSize? = nil
    ) throws -> ScreenDisplay {
        guard (0 ... 3).contains(surfaceRotation) else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The Android display rotation is not a Surface.ROTATION_* value."
            )
        }
        let unturned = surfaceRotation % 2 == 1
            ? try ScreenPixelSize(width: upright.height, height: upright.width)
            : upright
        return try ScreenDisplay(
            identifier: identifier,
            panelCount: 1,
            posture: nil,
            nativePixelSize: native ?? unturned,
            contentRotation: contentRotation(surfaceRotation: surfaceRotation)
        )
    }

    /// `Surface.ROTATION_90` draws the interface a quarter turn CLOCKWISE on the panel (the device
    /// turned counter-clockwise), so the native buffer comes upright with a quarter turn
    /// counter-clockwise: three clockwise turns. A foldable's lit panel turns the same way.
    package static func contentRotation(surfaceRotation: Int) -> Int {
        ((4 - surfaceRotation) % 4 + 4) % 4
    }

    /// `geometry` with the display `surfaceRotation` stands for; the physical orientation stays.
    /// `native` as in `display(upright:surfaceRotation:native:)`; one that does not have the
    /// pixels' shape once turned is not this panel's and is left out (logged).
    package static func geometry(
        _ geometry: ScreenGeometry,
        surfaceRotation: Int,
        native: ScreenPixelSize? = nil
    ) throws -> ScreenGeometry {
        guard let pixelSize = geometry.pixelSize else { return geometry }
        func decorated(_ native: ScreenPixelSize?) throws -> ScreenGeometry {
            try ScreenGeometry(
                viewportInScreenPoints: geometry.viewportInScreenPoints,
                pixelSize: pixelSize,
                scale: geometry.scale,
                devicePhysicalOrientation: geometry.devicePhysicalOrientation,
                display: display(upright: pixelSize, surfaceRotation: surfaceRotation, native: native),
                cornerRadii: geometry.cornerRadii
            )
        }
        guard let native else { return try decorated(nil) }
        do {
            return try decorated(native)
        } catch let error as TrailError where error.code == .protocolMismatch {
            let message = "android_single_display_native_other_shape native=\(native.width)x\(native.height) "
                + "pixels=\(pixelSize.width)x\(pixelSize.height) rotation=\(surfaceRotation)"
            AndroidLog.display.debug("\(message, privacy: .private)")
            return try decorated(nil)
        }
    }

    /// The panel's own buffer as `geometry` knows it: its display's, else its full pixels turned
    /// back by `surfaceRotation` (a quarter turn swaps the sides). nil without pixels. A buffer
    /// that does not fit the pixels it is attached to is left out there
    /// (`geometry(_:surfaceRotation:native:)`), so a geometry read before a turn never lends its
    /// shape.
    package static func nativePixelSize(of geometry: ScreenGeometry, surfaceRotation: Int) -> ScreenPixelSize? {
        if let native = geometry.display?.nativePixelSize { return native }
        guard let pixels = geometry.pixelSize else { return nil }
        guard surfaceRotation % 2 == 1 else { return pixels }
        do {
            return try ScreenPixelSize(width: pixels.height, height: pixels.width)
        } catch {
            AndroidLog.display.debug("android_single_display_native_unturned error=\(error: error)")
            return nil
        }
    }

    /// The panel at rest, interface unturned: the geometry a single-panel device's shell is
    /// drawn for. The AVD skin's artwork is the device in its natural orientation (most skins
    /// declare only that layout), and every client turns the picture into it by the live
    /// `contentRotation` (Desktop mirror, Captures, Clips). A foldable's geometry is returned as
    /// is: its posture picks its own artwork.
    package static func natural(_ geometry: ScreenGeometry) throws -> ScreenGeometry {
        guard let display = geometry.display, !display.isFoldable, display.contentRotation != 0 else {
            return geometry
        }
        let native = display.nativePixelSize
        return try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(
                x: 0,
                y: 0,
                width: Double(native.width) / geometry.scale,
                height: Double(native.height) / geometry.scale
            ),
            pixelSize: native,
            scale: geometry.scale,
            devicePhysicalOrientation: geometry.devicePhysicalOrientation,
            display: ScreenDisplay(
                identifier: display.identifier,
                panelCount: 1,
                posture: nil,
                nativePixelSize: native,
                contentRotation: 0
            ),
            // The radii are in the upright (interface) picture; the panel at rest is that picture
            // turned back by `contentRotation`.
            cornerRadii: geometry.cornerRadii?.turned(clockwiseQuarterTurns: -display.contentRotation)
        )
    }
}

extension ScreenGeometry {
    /// The same geometry without its display.
    package func withoutDisplay() throws -> ScreenGeometry {
        guard display != nil else { return self }
        return try ScreenGeometry(
            viewportInScreenPoints: viewportInScreenPoints,
            pixelSize: pixelSize,
            scale: scale,
            devicePhysicalOrientation: devicePhysicalOrientation,
            cornerRadii: cornerRadii
        )
    }
}
