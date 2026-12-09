import Foundation
import TrailLogging
import TrailRuntime

/// The geometry of a physical iPhone's screen, from lockdown (`com.apple.mobile.iTunes`: `ScreenWidth`,
/// `ScreenHeight` in pixels, portrait, and `ScreenScaleFactor`), in panel space.
///
/// This is the geometry of the VISIBLE screen (1206x2622 at scale 3 on an iPhone 17). The HEVC stream is
/// padded to the encoder's block size (1216x2656 decoded); the padding sits at the right and bottom, so a
/// client shows the top-left `pixelSize` of each decoded frame.
enum IOSDeviceDisplayGeometry {
    private static let logger = TrailLogger(.ios, "device-display")

    static func geometry(from info: IOSDeviceDisplayInfo, deviceID: DeviceID) throws -> ScreenGeometry {
        guard let width = info.widthPixels, let height = info.heightPixels, let scale = info.scale,
              width > 0, height > 0, scale > 0, scale.isFinite
        else {
            throw IOSDeviceMirrorError.unavailable(
                deviceID,
                message: "The physical device did not report its screen size.",
                reason: "screen_size_unavailable"
            )
        }
        do {
            return try ScreenGeometry(
                viewportInScreenPoints: ScreenRect(
                    x: 0,
                    y: 0,
                    width: Double(width) / scale,
                    height: Double(height) / scale
                ),
                pixelSize: ScreenPixelSize(width: width, height: height),
                scale: scale
            )
        } catch {
            logger.debug(
                "device screen geometry is incoherent",
                ["device": .id(deviceID.rawValue), "error.type": .type(of: error), "error": .error(error)]
            )
            throw IOSDeviceMirrorError.unavailable(
                deviceID,
                message: "The physical device reported an unusable screen size.",
                reason: "screen_size_unavailable"
            )
        }
    }

    /// Reads the (cached) screen size from the generation and maps it to the geometry.
    static func resolve(generation: any IOSDeviceGeneration, deviceID: DeviceID) async throws -> ScreenGeometry {
        let info: IOSDeviceDisplayInfo
        do {
            info = try await generation.displayInfo()
        } catch {
            logger.debug(
                "device screen size could not be read",
                ["device": .id(deviceID.rawValue), "error.type": .type(of: error), "error": .error(error)]
            )
            if let failure = error as? IOSDeviceGenerationFailure, case .unavailable = failure {
                throw IOSDeviceMirrorError.disconnected(
                    deviceID,
                    message: "The connection to the physical device was lost."
                )
            }
            throw IOSDeviceMirrorError.unavailable(
                deviceID,
                message: "The physical device's screen size could not be read. Retry.",
                reason: "screen_size_unreadable"
            )
        }
        if !info.issues.isEmpty {
            logger.debug(
                "device screen size read with issues",
                ["device": .id(deviceID.rawValue), "issues": .private(info.issues.joined(separator: "; "))]
            )
        }
        return try geometry(from: info, deviceID: deviceID)
    }
}
