import Foundation

public enum ScreenOutputLimits {
    public static let maximumScreenshotBytes = 32 * 1_024 * 1_024
}

public enum ScreenOrientation: String, Codable, Hashable, Sendable, CaseIterable {
    case portrait
    case landscape
    case unknown
}

public enum DevicePhysicalOrientation: String, Codable, Hashable, Sendable, CaseIterable {
    case portrait
    case portraitUpsideDown
    case landscapeLeft
    case landscapeRight
    case faceUp
    case faceDown
    case unknown
}

/// One point in the screen's own coordinate space, in points. Carries `AXActivationPoint`: the
/// point UIKit itself would use to activate an element, which the centre of its frame is not.
public struct ScreenPoint: Codable, Hashable, Sendable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public struct ScreenRect: Codable, Hashable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct ScreenPixelSize: Codable, Hashable, Sendable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

/// The display's official rounded-corner radii in pixels of the upright viewport.
public struct ScreenCornerRadii: Codable, Hashable, Sendable {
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

public struct ScreenGeometry: Codable, Hashable, Sendable {
    public let viewportInScreenPoints: ScreenRect
    public let pixelSize: ScreenPixelSize?
    public let scale: Double
    public let orientation: ScreenOrientation
    public let devicePhysicalOrientation: DevicePhysicalOrientation?
    /// Display identity, foldable posture and native-buffer rotation.
    public let display: ScreenDisplay?
    /// The display's official corner radii in upright pixels; nil when unknown.
    public let cornerRadii: ScreenCornerRadii?

    public init(
        viewportInScreenPoints: ScreenRect,
        pixelSize: ScreenPixelSize? = nil,
        scale: Double,
        orientation: ScreenOrientation,
        devicePhysicalOrientation: DevicePhysicalOrientation? = nil,
        display: ScreenDisplay? = nil,
        cornerRadii: ScreenCornerRadii? = nil
    ) {
        self.viewportInScreenPoints = viewportInScreenPoints
        self.pixelSize = pixelSize
        self.scale = scale
        self.orientation = orientation
        self.devicePhysicalOrientation = devicePhysicalOrientation
        self.display = display
        self.cornerRadii = cornerRadii
    }
}

public struct ScreenInfo: Codable, Hashable, Sendable {
    public let deviceID: String
    public let geometry: ScreenGeometry
    public let sessionID: String
    public let generation: UInt64
    public let capturedAtMonotonicNanoseconds: UInt64
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        geometry: ScreenGeometry,
        sessionID: String,
        generation: UInt64,
        capturedAtMonotonicNanoseconds: UInt64,
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.geometry = geometry
        self.sessionID = sessionID
        self.generation = generation
        self.capturedAtMonotonicNanoseconds = capturedAtMonotonicNanoseconds
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case geometry
        case sessionID = "sessionId"
        case generation
        case capturedAtMonotonicNanoseconds
        case metadata
    }
}

/// A bounded PNG and its validated provenance. This value is intentionally not Codable:
/// transport framing owns the binary representation, while callers choose persistence.
public struct ScreenCapture: Hashable, Sendable {
    public let deviceID: String
    public let png: Data
    public let geometry: ScreenGeometry
    public let sha256: String
    public let sessionID: String
    public let generation: UInt64
    public let capturedAtMonotonicNanoseconds: UInt64
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        png: Data,
        geometry: ScreenGeometry,
        sha256: String,
        sessionID: String,
        generation: UInt64,
        capturedAtMonotonicNanoseconds: UInt64,
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.png = png
        self.geometry = geometry
        self.sha256 = sha256
        self.sessionID = sessionID
        self.generation = generation
        self.capturedAtMonotonicNanoseconds = capturedAtMonotonicNanoseconds
        self.metadata = metadata
    }
}
