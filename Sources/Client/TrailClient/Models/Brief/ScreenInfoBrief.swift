import Foundation

/// The brief form of the screen's geometry (`ScreenInfo`): the viewport as `[width, height]` in
/// points, the scale and the orientation. Not in it: pixel size, display, corner radii, ids,
/// timestamps and `metadata`.
public struct ScreenInfoBrief: Codable, Hashable, Sendable {
    public let viewport: [Double]
    public let scale: Double
    public let orientation: ScreenOrientation

    public init(viewport: [Double], scale: Double, orientation: ScreenOrientation) {
        self.viewport = viewport
        self.scale = scale
        self.orientation = orientation
    }

    public init(_ info: ScreenInfo) {
        let viewport = info.geometry.viewportInScreenPoints
        self.init(
            viewport: [viewport.width, viewport.height],
            scale: info.geometry.scale,
            orientation: info.geometry.orientation
        )
    }
}
