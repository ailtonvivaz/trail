import CoreGraphics
import Foundation
import TrailMedia

/// The display's official rounded-corner radii, in pixels of the upright picture
/// (`MirrorScreenGeometry.pixelSize`).
public struct MirrorScreenCornerRadii: Codable, Hashable, Sendable {
    public let topLeft: Double
    public let topRight: Double
    public let bottomRight: Double
    public let bottomLeft: Double

    public init(topLeft: Double, topRight: Double, bottomRight: Double, bottomLeft: Double) {
        self.topLeft = topLeft
        self.topRight = topRight
        self.bottomRight = bottomRight
        self.bottomLeft = bottomLeft
    }
}

/// The device screen the stream shows: viewport in points, buffer in pixels and how it is held.
public struct MirrorScreenGeometry: Codable, Hashable, Sendable {
    public let viewportX: Double
    public let viewportY: Double
    public let viewportWidth: Double
    public let viewportHeight: Double
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let scale: Double
    public let orientation: String
    public let physicalOrientation: String?
    /// A multi-panel (foldable) display, such as the iPhone Duo.
    public var isFoldable = false
    /// The lit panel of a foldable display; nil on a single-panel device.
    public var foldPanel: FoldPanel?
    /// Clockwise quarter turns that bring the panel's native buffer upright (stream frames
    /// arrive upright).
    public var contentRotation: ScreenContentRotation = .none
    /// The display's official corner radii in upright pixels; nil when the platform did not say.
    public var cornerRadii: MirrorScreenCornerRadii?

    public var pixelSize: CGSize {
        CGSize(width: pixelWidth, height: pixelHeight)
    }

    /// Whether a device frame resolved for `other` fits this screen. Only the screen's shape
    /// decides: the host (pre-Runner) and the Runner report the same screen with or without
    /// the physical sensor orientation, which never changes the shell artwork.
    public func fitsSameDeviceFrame(as other: MirrorScreenGeometry) -> Bool {
        viewportWidth == other.viewportWidth
            && viewportHeight == other.viewportHeight
            && pixelWidth == other.pixelWidth
            && pixelHeight == other.pixelHeight
            && scale == other.scale
            && orientation == other.orientation
    }

    /// Whether `other` is this screen, held either way: a shell drawn for the other quarter turn
    /// still fits once turned (`HeldDeviceView`).
    public func fitsSameDevice(as other: MirrorScreenGeometry) -> Bool {
        guard scale == other.scale else { return false }
        return (pixelWidth == other.pixelWidth && pixelHeight == other.pixelHeight)
            || (pixelWidth == other.pixelHeight && pixelHeight == other.pixelWidth)
    }

    public init(
        viewportX: Double,
        viewportY: Double,
        viewportWidth: Double,
        viewportHeight: Double,
        pixelWidth: Int,
        pixelHeight: Int,
        scale: Double,
        orientation: String,
        physicalOrientation: String?,
        isFoldable: Bool = false,
        foldPanel: FoldPanel? = nil,
        contentRotation: ScreenContentRotation = .none,
        cornerRadii: MirrorScreenCornerRadii? = nil
    ) {
        self.viewportX = viewportX
        self.viewportY = viewportY
        self.viewportWidth = viewportWidth
        self.viewportHeight = viewportHeight
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.scale = scale
        self.orientation = orientation
        self.physicalOrientation = physicalOrientation
        self.isFoldable = isFoldable
        self.foldPanel = foldPanel
        self.contentRotation = contentRotation
        self.cornerRadii = cornerRadii
    }
}
