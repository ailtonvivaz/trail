import Foundation

public enum ScreenOutputLimits {
    public static let maximumScreenshotBytes = 32 * 1_024 * 1_024
}

public enum ScreenOrientation: String, Codable, Sendable, Hashable, CaseIterable {
    case portrait
    case landscape
    case unknown
}

public enum DevicePhysicalOrientation: String, Codable, Sendable, Hashable, CaseIterable {
    case portrait
    case portraitUpsideDown
    case landscapeLeft
    case landscapeRight
    case faceUp
    case faceDown
    case unknown
}

/// Which panel of a foldable device is lit. `folded` lights the cover; `unfolded` lights the
/// inner panel. Single-panel devices report no posture.
public enum DevicePosture: String, Codable, Sendable, Hashable, CaseIterable {
    case folded
    case unfolded
}

/// The display a geometry was measured on.
///
/// `identifier` is the platform's display identity (iOS: the CoreSimulator screen ID). A
/// foldable has `panelCount > 1` and a `posture`. Screenshots and viewport points are upright;
/// `nativePixelSize` is the panel's native (digitizer) buffer and `contentRotation` the number
/// of clockwise quarter turns that bring it upright. Stream frames carry their own shape.
public struct ScreenDisplay: Codable, Sendable, Hashable {
    public let identifier: Int
    public let panelCount: Int
    public let posture: DevicePosture?
    public let nativePixelSize: ScreenPixelSize
    public let contentRotation: Int

    public init(
        identifier: Int,
        panelCount: Int,
        posture: DevicePosture?,
        nativePixelSize: ScreenPixelSize,
        contentRotation: Int
    ) throws {
        guard identifier >= 0, panelCount >= 1, (0 ... 3).contains(contentRotation) else {
            throw TrailError(
                code: .protocolMismatch,
                message: "Screen display identity, panel count or rotation is invalid."
            )
        }
        guard (panelCount > 1) == (posture != nil) else {
            throw TrailError(
                code: .protocolMismatch,
                message: "Only a multi-panel display reports a posture."
            )
        }
        self.identifier = identifier
        self.panelCount = panelCount
        self.posture = posture
        self.nativePixelSize = nativePixelSize
        self.contentRotation = contentRotation
    }

    public var isFoldable: Bool { panelCount > 1 }

    /// Maps a point normalized in the upright viewport to the same point normalized in the native
    /// buffer, undoing `contentRotation`. Digitizer input and the platform accessibility
    /// hit-test address the native buffer, whatever the interface orientation.
    public func nativeNormalized(x u: Double, y v: Double) -> (x: Double, y: Double) {
        switch ((contentRotation % 4) + 4) % 4 {
        case 1: (v, 1 - u)
        case 2: (1 - u, 1 - v)
        case 3: (1 - v, u)
        default: (u, v)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case identifier
        case panelCount
        case posture
        case nativePixelSize
        case contentRotation
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            identifier: container.decode(Int.self, forKey: .identifier),
            panelCount: container.decode(Int.self, forKey: .panelCount),
            posture: container.decodeIfPresent(DevicePosture.self, forKey: .posture),
            nativePixelSize: container.decode(ScreenPixelSize.self, forKey: .nativePixelSize),
            contentRotation: container.decode(Int.self, forKey: .contentRotation)
        )
    }
}

/// The display's official rounded-corner radii, in pixels of the UPRIGHT viewport (the same
/// pixels as `ScreenGeometry.pixelSize`). Corner names follow the upright picture, so a frameless
/// mirror clips with them whatever the interface rotation.
public struct ScreenCornerRadii: Codable, Sendable, Hashable {
    public let topLeft: Double
    public let topRight: Double
    public let bottomRight: Double
    public let bottomLeft: Double

    public init(
        topLeft: Double,
        topRight: Double,
        bottomRight: Double,
        bottomLeft: Double
    ) throws {
        let values = [topLeft, topRight, bottomRight, bottomLeft]
        guard values.allSatisfy({ $0.isFinite && $0 >= 0 }) else {
            throw TrailError(
                code: .protocolMismatch,
                message: "Screen corner radii must be finite and non-negative."
            )
        }
        self.topLeft = topLeft
        self.topRight = topRight
        self.bottomRight = bottomRight
        self.bottomLeft = bottomLeft
    }

    public var isZero: Bool {
        topLeft == 0 && topRight == 0 && bottomRight == 0 && bottomLeft == 0
    }

    /// The radii after the picture is resampled uniformly by `factor` (an encoded stream).
    public func scaled(by factor: Double) throws -> ScreenCornerRadii {
        try ScreenCornerRadii(
            topLeft: topLeft * factor,
            topRight: topRight * factor,
            bottomRight: bottomRight * factor,
            bottomLeft: bottomLeft * factor
        )
    }

    /// The radii after the picture turns `quarterTurns` clockwise quarter turns (negative turns
    /// go counter-clockwise): each corner moves to where the turn carries it.
    public func turned(clockwiseQuarterTurns quarterTurns: Int) -> ScreenCornerRadii {
        let corners = [topLeft, topRight, bottomRight, bottomLeft]
        let shift = ((quarterTurns % 4) + 4) % 4
        let moved = (0 ..< 4).map { corners[($0 - shift + 4) % 4] }
        // Values were validated at construction and are only permuted.
        return ScreenCornerRadii(
            validatedTopLeft: moved[0],
            topRight: moved[1],
            bottomRight: moved[2],
            bottomLeft: moved[3]
        )
    }

    private init(validatedTopLeft: Double, topRight: Double, bottomRight: Double, bottomLeft: Double) {
        topLeft = validatedTopLeft
        self.topRight = topRight
        self.bottomRight = bottomRight
        self.bottomLeft = bottomLeft
    }

    private enum CodingKeys: String, CodingKey {
        case topLeft
        case topRight
        case bottomRight
        case bottomLeft
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            topLeft: container.decode(Double.self, forKey: .topLeft),
            topRight: container.decode(Double.self, forKey: .topRight),
            bottomRight: container.decode(Double.self, forKey: .bottomRight),
            bottomLeft: container.decode(Double.self, forKey: .bottomLeft)
        )
    }
}

/// One point in the screen's own coordinate space, in points (not normalized, not pixels).
///
/// It exists for `AXActivationPoint`: the point UIKit itself would use to activate an element.
/// The centre of an element's frame is NOT a substitute — on a settings row the frame spans the
/// whole row and its centre lands on the label, where a tap does nothing, while the activation
/// point lands on the control.
public struct ScreenPoint: Codable, Sendable, Hashable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) throws {
        guard x.isFinite, y.isFinite else {
            throw TrailError(
                code: .protocolMismatch,
                message: "Screen points must contain finite coordinates."
            )
        }
        self.x = x
        self.y = y
    }

    private enum CodingKeys: String, CodingKey {
        case x
        case y
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            x: container.decode(Double.self, forKey: .x),
            y: container.decode(Double.self, forKey: .y)
        )
    }
}

public struct ScreenRect: Codable, Sendable, Hashable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) throws {
        guard x.isFinite, y.isFinite, width.isFinite, height.isFinite,
              width >= 0, height >= 0
        else {
            throw TrailError(
                code: .protocolMismatch,
                message: "Screen rectangles must contain finite, non-negative dimensions."
            )
        }
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var isEmpty: Bool { width == 0 || height == 0 }

    private enum CodingKeys: String, CodingKey {
        case x
        case y
        case width
        case height
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            x: container.decode(Double.self, forKey: .x),
            y: container.decode(Double.self, forKey: .y),
            width: container.decode(Double.self, forKey: .width),
            height: container.decode(Double.self, forKey: .height)
        )
    }
}

public struct ScreenPixelSize: Codable, Sendable, Hashable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) throws {
        guard width > 0, height > 0 else {
            throw TrailError(
                code: .protocolMismatch,
                message: "Screen pixel dimensions must be positive."
            )
        }
        self.width = width
        self.height = height
    }

    private enum CodingKeys: String, CodingKey {
        case width
        case height
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            width: container.decode(Int.self, forKey: .width),
            height: container.decode(Int.self, forKey: .height)
        )
    }
}

public struct ScreenGeometry: Codable, Sendable, Hashable {
    public let viewportInScreenPoints: ScreenRect
    public let pixelSize: ScreenPixelSize?
    public let scale: Double
    public let orientation: ScreenOrientation
    public let devicePhysicalOrientation: DevicePhysicalOrientation?
    /// Display identity, posture and native-buffer rotation; absent when the platform does not
    /// report them. A posture change is a geometry change.
    public let display: ScreenDisplay?
    /// The display's official corner radii in upright pixels; nil when the platform did not say.
    public let cornerRadii: ScreenCornerRadii?

    public init(
        viewportInScreenPoints: ScreenRect,
        pixelSize: ScreenPixelSize? = nil,
        scale: Double,
        devicePhysicalOrientation: DevicePhysicalOrientation? = nil,
        display: ScreenDisplay? = nil,
        cornerRadii: ScreenCornerRadii? = nil
    ) throws {
        guard !viewportInScreenPoints.isEmpty, scale.isFinite, scale > 0 else {
            throw TrailError(
                code: .protocolMismatch,
                message: "Screen geometry must contain a non-empty viewport and positive scale."
            )
        }
        if let pixelSize {
            let expectedWidth = viewportInScreenPoints.width * scale
            let expectedHeight = viewportInScreenPoints.height * scale
            guard abs(Double(pixelSize.width) - expectedWidth) <= 1,
                  abs(Double(pixelSize.height) - expectedHeight) <= 1
            else {
                throw TrailError(
                    code: .protocolMismatch,
                    message: "Screen point, pixel and scale dimensions are incoherent.",
                    details: [
                        .init(
                            key: "points",
                            value: "\(viewportInScreenPoints.width)x\(viewportInScreenPoints.height)"
                        ),
                        .init(key: "pixels", value: "\(pixelSize.width)x\(pixelSize.height)"),
                        .init(key: "scale", value: String(scale)),
                    ]
                )
            }
        }
        self.viewportInScreenPoints = viewportInScreenPoints
        self.pixelSize = pixelSize
        self.scale = scale
        self.orientation = Self.orientation(for: viewportInScreenPoints)
        if let display, let pixelSize {
            let quarterTurned = display.contentRotation % 2 == 1
            let nativeWidth = quarterTurned
                ? display.nativePixelSize.height
                : display.nativePixelSize.width
            let nativeHeight = quarterTurned
                ? display.nativePixelSize.width
                : display.nativePixelSize.height
            // The pixels are the panel's native buffer upright, possibly resampled by a producer
            // (an encoded stream is capped in size): same shape, any uniform scale.
            let scale = Double(pixelSize.width) / Double(nativeWidth)
            guard nativeWidth > 0, scale.isFinite,
                  abs(Double(nativeHeight) * scale - Double(pixelSize.height)) <= 2
            else {
                throw TrailError(
                    code: .protocolMismatch,
                    message: "The display's native buffer does not match the upright pixels."
                )
            }
        }
        self.devicePhysicalOrientation = devicePhysicalOrientation
        self.display = display
        self.cornerRadii = cornerRadii
    }

    /// The same geometry with `cornerRadii` (nil clears them).
    public func withCornerRadii(_ cornerRadii: ScreenCornerRadii?) throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: viewportInScreenPoints,
            pixelSize: pixelSize,
            scale: scale,
            devicePhysicalOrientation: devicePhysicalOrientation,
            display: display,
            cornerRadii: cornerRadii
        )
    }

    /// The device posture, when the device is foldable.
    public var posture: DevicePosture? { display?.posture }

    private static func orientation(for viewport: ScreenRect) -> ScreenOrientation {
        if viewport.width < viewport.height { return .portrait }
        if viewport.width > viewport.height { return .landscape }
        return .unknown
    }

    private enum CodingKeys: String, CodingKey {
        case viewportInScreenPoints
        case pixelSize
        case scale
        case orientation
        case devicePhysicalOrientation
        case display
        case cornerRadii
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let declaredOrientation = try container.decode(ScreenOrientation.self, forKey: .orientation)
        try self.init(
            viewportInScreenPoints: container.decode(ScreenRect.self, forKey: .viewportInScreenPoints),
            pixelSize: container.decodeIfPresent(ScreenPixelSize.self, forKey: .pixelSize),
            scale: container.decode(Double.self, forKey: .scale),
            devicePhysicalOrientation: container.decodeIfPresent(
                DevicePhysicalOrientation.self,
                forKey: .devicePhysicalOrientation
            ),
            display: container.decodeIfPresent(ScreenDisplay.self, forKey: .display),
            cornerRadii: container.decodeIfPresent(ScreenCornerRadii.self, forKey: .cornerRadii)
        )
        guard orientation == declaredOrientation else {
            throw TrailError(
                code: .protocolMismatch,
                message: "Screen orientation does not match the declared viewport."
            )
        }
    }
}

public struct ScreenInfo: Codable, Sendable, Hashable {
    public let deviceID: DeviceID
    public let geometry: ScreenGeometry
    public let sessionID: String
    public let generation: UInt64
    public let capturedAtMonotonicNanoseconds: UInt64

    public init(
        deviceID: DeviceID,
        geometry: ScreenGeometry,
        sessionID: String,
        generation: UInt64,
        capturedAtMonotonicNanoseconds: UInt64
    ) throws {
        guard !sessionID.isEmpty, generation > 0 else {
            throw TrailError(
                code: .internal,
                message: "Screen provenance must identify a live Session generation."
            )
        }
        self.deviceID = deviceID
        self.geometry = geometry
        self.sessionID = sessionID
        self.generation = generation
        self.capturedAtMonotonicNanoseconds = capturedAtMonotonicNanoseconds
    }
}

public struct PlatformScreenshot: Sendable, Hashable {
    public let png: Data
    public let geometry: ScreenGeometry
    public let sha256: String

    public init(png: Data, geometry: ScreenGeometry, sha256: String) throws {
        guard !png.isEmpty, png.count <= ScreenOutputLimits.maximumScreenshotBytes else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The screenshot exceeded the bounded PNG payload."
            )
        }
        guard sha256.count == 64,
              sha256.utf8.allSatisfy({ byte in
                  (48 ... 57).contains(byte) || (97 ... 102).contains(byte)
              })
        else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The screenshot SHA-256 digest is malformed."
            )
        }
        let parsedSize = try PNGHeader.pixelSize(in: png)
        guard geometry.pixelSize == parsedSize else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The screenshot PNG dimensions do not match its declared geometry."
            )
        }
        self.png = png
        self.geometry = geometry
        self.sha256 = sha256
    }
}

public struct ScreenCapture: Sendable, Hashable {
    public let deviceID: DeviceID
    public let png: Data
    public let geometry: ScreenGeometry
    public let sha256: String
    public let sessionID: String
    public let generation: UInt64
    public let capturedAtMonotonicNanoseconds: UInt64

    public init(
        deviceID: DeviceID,
        platform: PlatformScreenshot,
        sessionID: String,
        generation: UInt64,
        capturedAtMonotonicNanoseconds: UInt64
    ) throws {
        guard !sessionID.isEmpty, generation > 0 else {
            throw TrailError(
                code: .internal,
                message: "Screenshot provenance must identify a live Session generation."
            )
        }
        self.deviceID = deviceID
        self.png = platform.png
        self.geometry = platform.geometry
        self.sha256 = platform.sha256
        self.sessionID = sessionID
        self.generation = generation
        self.capturedAtMonotonicNanoseconds = capturedAtMonotonicNanoseconds
    }
}

public enum PNGHeader {
    private static let signature: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]

    public static func pixelSize(in data: Data) throws -> ScreenPixelSize {
        guard data.count >= 24,
              Array(data.prefix(8)) == signature,
              String(decoding: data[12 ..< 16], as: UTF8.self) == "IHDR"
        else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The screenshot payload is not a valid PNG header."
            )
        }
        let width = readUInt32(data[16 ..< 20])
        let height = readUInt32(data[20 ..< 24])
        guard let width = Int(exactly: width), let height = Int(exactly: height) else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The screenshot PNG dimensions are not representable."
            )
        }
        return try ScreenPixelSize(width: width, height: height)
    }

    private static func readUInt32(_ bytes: Data.SubSequence) -> UInt32 {
        bytes.reduce(into: UInt32(0)) { value, byte in
            value = (value << 8) | UInt32(byte)
        }
    }
}
