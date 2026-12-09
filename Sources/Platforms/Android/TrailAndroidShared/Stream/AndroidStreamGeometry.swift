import Foundation
import TrailRuntime

/// The geometry a screen stream declares for the video it encodes: the device's declared geometry
/// (viewport in points, display, physical orientation) with the video's own pixel size. Shared by
/// every Android producer so the mirror and the Session agree on coordinates.
package enum AndroidStreamGeometry {
    /// The encoded video is the declared geometry resampled uniformly. When the video has the
    /// declared viewport's shape turned a quarter (the interface turned since it was read), the
    /// viewport turns with it: the shape decides, since an orientation can be unknown. A declared
    /// shape that still cannot describe the video (the other panel of a foldable mid-switch)
    /// derives the viewport from the video at the declared width's scale instead of failing the
    /// stream (logged).
    package static func encoded(width: Int, height: Int, declared: ScreenGeometry) throws -> ScreenGeometry {
        let declaredViewport = declared.viewportInScreenPoints
        let turned = isTransposed(viewport: declaredViewport, width: width, height: height)
        var viewport = try ScreenRect(
            x: declaredViewport.x,
            y: declaredViewport.y,
            width: turned ? declaredViewport.height : declaredViewport.width,
            height: turned ? declaredViewport.width : declaredViewport.height
        )
        let widthScale = Double(width) / viewport.width
        let heightScale = Double(height) / viewport.height
        var scale = (widthScale + heightScale) / 2
        // The encoder rounds the video's sides (to a multiple of 16 on the Pixel 10 Pro Fold's outer
        // panel: 1080x2364 encoded as 730x1600), so the shared scale can miss a side by more than the
        // pixel ScreenGeometry allows; the video then decides the viewport's height too.
        let roundedOff = abs(viewport.width * scale - Double(width)) > 1
            || abs(viewport.height * scale - Double(height)) > 1
        if abs(widthScale - heightScale) / scale > 0.02 || roundedOff {
            debugLog(
                "android_stream_declared_geometry_other_shape video=\(width)x\(height) "
                    + "declared=\(declaredViewport.width)x\(declaredViewport.height) rounded=\(roundedOff); deriving the viewport"
            )
            scale = widthScale
            viewport = try ScreenRect(
                x: viewport.x, y: viewport.y, width: viewport.width,
                height: Double(height) / widthScale
            )
        }
        let pixelSize = try ScreenPixelSize(width: width, height: height)
        // The radii are pixels of the declared picture; the video resamples it uniformly.
        let cornerRadii: ScreenCornerRadii?
        if let radii = declared.cornerRadii, let declaredPixels = declared.pixelSize {
            let declaredWidth = turned ? declaredPixels.height : declaredPixels.width
            cornerRadii = try radii.scaled(by: Double(width) / Double(declaredWidth))
        } else {
            cornerRadii = declared.cornerRadii
        }
        do {
            return try ScreenGeometry(
                viewportInScreenPoints: viewport,
                pixelSize: pixelSize,
                scale: scale,
                devicePhysicalOrientation: declared.devicePhysicalOrientation,
                display: declared.display,
                cornerRadii: cornerRadii
            )
        } catch let error as TrailError where error.code == .protocolMismatch {
            // The declared display is another panel than the video shows: the last frame of the
            // panel the guest just left, redrawn for a turn while the live geometry already names
            // the new panel. The epoch goes without a display rather than ending the stream; the
            // new panel's first frame opens its own epoch with the right one.
            guard let display = declared.display else { throw error }
            debugLog(
                "android_stream_declared_display_other_panel video=\(width)x\(height) "
                    + "display=\(display.identifier) native=\(display.nativePixelSize.width)x\(display.nativePixelSize.height) "
                    + "rotation=\(display.contentRotation); the epoch goes without a display"
            )
            return try ScreenGeometry(
                viewportInScreenPoints: viewport,
                pixelSize: pixelSize,
                scale: scale,
                devicePhysicalOrientation: declared.devicePhysicalOrientation,
                cornerRadii: cornerRadii
            )
        }
    }

    /// `declared` with its display drawn at the epoch's own interface turn. A foldable's display
    /// is read when the epoch starts and can be a turn behind or ahead of the frames (the guest
    /// turns the buffer and the interface apart): the turn the frames were made upright with is
    /// the one they carry, as on a single panel (`AndroidSingleDisplay`). The geometry's pixel
    /// size is left to `encoded`, which takes the video's.
    package static func declared(_ declared: ScreenGeometry, surfaceRotation: Int) throws -> ScreenGeometry {
        guard let display = declared.display, (0 ... 3).contains(surfaceRotation) else { return declared }
        let turn = AndroidSingleDisplay.contentRotation(surfaceRotation: surfaceRotation)
        guard display.contentRotation != turn else { return declared }
        return try ScreenGeometry(
            viewportInScreenPoints: declared.viewportInScreenPoints,
            scale: declared.scale,
            devicePhysicalOrientation: declared.devicePhysicalOrientation,
            display: ScreenDisplay(
                identifier: display.identifier,
                panelCount: display.panelCount,
                posture: display.posture,
                nativePixelSize: display.nativePixelSize,
                contentRotation: turn
            )
        )
    }

    /// Whether the video's aspect is closer to the viewport turned a quarter than to it as is.
    static func isTransposed(viewport: ScreenRect, width: Int, height: Int) -> Bool {
        guard viewport.width > 0, viewport.height > 0, width > 0, height > 0 else { return false }
        let video = Double(width) / Double(height)
        let direct = viewport.width / viewport.height
        let turned = viewport.height / viewport.width
        return abs(log(turned / video)) < abs(log(direct / video))
    }

    /// The video is the live geometry resampled uniformly (same orientation: a turn the guest has
    /// not reported yet is a disagreement, not a match).
    /// The encoder rounds each side of the video to an even pixel count, so the side scaled from
    /// the rounded one can miss by more than the rounding: Pixel 10 Pro Fold's cover, 1080×2364,
    /// streams as 730×1600 (730.96 rounded), whose height, read from that width, misses by 2.1.
    /// Either side matching within 2 pixels is the same shape.
    package static func sameShape(_ live: ScreenGeometry, width: Int, height: Int) -> Bool {
        guard let pixelSize = live.pixelSize, pixelSize.width > 0, pixelSize.height > 0 else { return false }
        let heightFromWidth = Double(pixelSize.height) * Double(width) / Double(pixelSize.width)
        let widthFromHeight = Double(pixelSize.width) * Double(height) / Double(pixelSize.height)
        return abs(heightFromWidth - Double(height)) <= 2 || abs(widthFromHeight - Double(width)) <= 2
    }

    private static func debugLog(_ message: String) {
        AndroidLog.stream.debug("\(message, privacy: .private)")
    }
}
