import CoreGraphics
import Foundation
import TrailLogging
// The framed-Capture model every host shares (style, shell, geometry); TrailMedia draws it on the Mac.
@_exported import TrailCaptureFrame

/// Clockwise quarter turns between a panel's native buffer and the picture as the interface draws it.
public enum ScreenContentRotation: Int, Codable, Hashable, Sendable {
    case none = 0
    case clockwise90 = 1
    case clockwise180 = 2
    case counterClockwise90 = 3

    public var swapsAxes: Bool {
        self == .clockwise90 || self == .counterClockwise90
    }
}

/// The panel a foldable device lights: the cover while folded, the inner panel while unfolded.
public enum FoldPanel: String, Codable, Hashable, Sendable {
    case cover
    case inner
}

/// Apple's iPhone Duo poses by name, in menu order: the shape of the fold, apart from how the
/// device is held. The daemon owns each preset (hinge angle, lit panel and, for the tent and the
/// laptop, the orientation they are put down in); the 3D model places the device for each one.
public enum FoldPoseName: String, CaseIterable, Codable, Hashable, Sendable {
    case closed
    case tent
    case laptop
    case book
    case open

    /// The orientation the daemon's preset turns the device to (`DevicePhysicalOrientation` raw
    /// value), mirrored here so the 3D model can start toward a pose before the daemon reaches
    /// it; nil for a pose that leaves the device held as it is.
    public var ownOrientation: String? {
        switch self {
        case .tent, .laptop: "landscapeLeft"
        case .closed, .book, .open: nil
        }
    }

    /// The orientation the pose is drawn in when nothing says how the device is held.
    public var presetOrientation: String {
        ownOrientation ?? "portrait"
    }

    public var presetPanel: FoldPanel {
        switch self {
        case .closed, .tent: .cover
        case .laptop, .book, .open: .inner
        }
    }
}

/// A video's codec: HEVC is smaller, H.264 plays everywhere.
public enum VideoCodec: String, Codable, Hashable, Sendable, CaseIterable {
    case hevc
    case h264
}

/// How the screen is shown to simulate a vision condition: a color matrix in linear light
/// (row-major 3x3) or a blur, in points.
public enum ScreenVisionEffect: Equatable, Sendable {
    case none
    case colorMatrix([Double])
    case gaussianBlur(standardDeviation: Double)

    public static let identityMatrix: [Double] = [1, 0, 0, 0, 1, 0, 0, 0, 1]
}

enum MediaLog {
    static let render = TrailLogger(.media, "render")
}

/// Mirroring of a physical iOS device over USB.
public enum PhysicalDeviceMirroring {
    /// The last iOS major version whose USB mirror runs through CoreMediaIO (macOS Camera
    /// permission); later versions use CoreDevice's media stream. The text that names the
    /// versions reads this, so the limit lives in one place.
    public static let lastCoreMediaIOMajorVersion = 26
}
