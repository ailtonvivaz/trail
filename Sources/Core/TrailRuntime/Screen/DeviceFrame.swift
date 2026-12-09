import Crypto
import Foundation

public enum DeviceFrameLimits {
    public static let maximumLayers = 8
    public static let maximumAssetBytes = 32 * 1_024 * 1_024
    public static let maximumTotalAssetBytes = 64 * 1_024 * 1_024
    public static let maximumSourceRevisionLength = 256
}

/// Provider-neutral compositing roles. Product layers never branch on iOS or Android.
public enum DeviceFrameLayerRole: String, Codable, Sendable, Hashable, CaseIterable {
    case shellUnderlay = "shell_underlay"
    case shellOverlay = "shell_overlay"
    case displayMask = "display_mask"
}

public enum DeviceFrameMaskPolarity: String, Codable, Sendable, Hashable, CaseIterable {
    /// Opaque pixels are visible display content.
    case visibleAlpha = "visible_alpha"
    /// Opaque pixels are physical occlusions that must be subtracted from the display.
    case occludedAlpha = "occluded_alpha"
}

public struct DeviceFrameCornerRadii: Codable, Sendable, Hashable {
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
                code: .invalidArgument,
                message: "Device frame corner radii must be finite and non-negative."
            )
        }
        self.topLeft = topLeft
        self.topRight = topRight
        self.bottomRight = bottomRight
        self.bottomLeft = bottomLeft
    }
}

public struct DeviceFrameLayer: Sendable, Hashable {
    public let role: DeviceFrameLayerRole
    public let maskPolarity: DeviceFrameMaskPolarity?
    public let pixelSize: ScreenPixelSize
    public let sourceRect: ScreenRect
    public let destinationRect: ScreenRect
    public let contentType: String
    public let data: Data
    public let sha256: String

    public init(
        role: DeviceFrameLayerRole,
        maskPolarity: DeviceFrameMaskPolarity? = nil,
        pixelSize: ScreenPixelSize,
        sourceRect: ScreenRect? = nil,
        destinationRect: ScreenRect,
        contentType: String,
        data: Data
    ) throws {
        switch role {
        case .displayMask:
            guard maskPolarity != nil else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "A device frame display mask must declare its alpha polarity."
                )
            }
        case .shellUnderlay, .shellOverlay:
            guard maskPolarity == nil else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "Only a device frame display mask may declare alpha polarity."
                )
            }
        }
        let normalizedContentType = contentType
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard normalizedContentType.hasPrefix("image/") else {
            throw TrailError(
                code: .invalidArgument,
                message: "A device frame layer must use an image content type."
            )
        }
        guard !data.isEmpty, data.count <= DeviceFrameLimits.maximumAssetBytes else {
            throw TrailError(
                code: .invalidArgument,
                message: "A device frame layer must be non-empty and bounded.",
                details: [
                    .init(
                        key: "maximumBytes",
                        value: String(DeviceFrameLimits.maximumAssetBytes)
                    ),
                ]
            )
        }
        let resolvedSourceRect = try sourceRect ?? ScreenRect(
            x: 0,
            y: 0,
            width: Double(pixelSize.width),
            height: Double(pixelSize.height)
        )
        try Self.validate(
            rect: resolvedSourceRect,
            name: "source",
            width: Double(pixelSize.width),
            height: Double(pixelSize.height)
        )
        self.role = role
        self.maskPolarity = maskPolarity
        self.pixelSize = pixelSize
        self.sourceRect = resolvedSourceRect
        self.destinationRect = destinationRect
        self.contentType = normalizedContentType
        self.data = data
        self.sha256 = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    fileprivate static func validate(
        rect: ScreenRect,
        name: String,
        width: Double,
        height: Double
    ) throws {
        let values = [rect.x, rect.y, rect.width, rect.height]
        guard values.allSatisfy(\.isFinite),
              rect.x >= 0, rect.y >= 0,
              rect.width > 0, rect.height > 0,
              rect.x + rect.width <= width,
              rect.y + rect.height <= height
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "The device frame \(name) rectangle must fit inside its coordinate space."
            )
        }
    }
}

/// A small PNG carried inline with its frame: a button's cap is a few kilobytes.
public struct DeviceFrameInlineImage: Codable, Sendable, Hashable {
    public static let maximumBytes = 256 * 1_024

    public let pixelSize: ScreenPixelSize
    public let data: Data

    public init(pixelSize: ScreenPixelSize, data: Data) throws {
        guard !data.isEmpty, data.count <= Self.maximumBytes else {
            throw TrailError(
                code: .invalidArgument,
                message: "A device frame button image must be a non-empty, bounded PNG."
            )
        }
        self.pixelSize = pixelSize
        self.data = data
    }
}

/// A button's cap, drawn apart from the shell so it can slide out under the pointer and change
/// when pressed, as the Simulator does. Rects are in frame pixels.
public struct DeviceFrameButtonArtwork: Codable, Sendable, Hashable {
    /// Where the cap rests.
    public let restRect: ScreenRect
    /// Where the cap slides to under the pointer.
    public let revealedRect: ScreenRect
    public let image: DeviceFrameInlineImage
    /// The cap while held down; nil draws `image`.
    public let pressedImage: DeviceFrameInlineImage?
    /// For a cap behind the case: where it may show. Nil for a cap drawn over the case.
    public let well: DeviceFrameButtonWell?

    public init(
        restRect: ScreenRect,
        revealedRect: ScreenRect,
        image: DeviceFrameInlineImage,
        pressedImage: DeviceFrameInlineImage?,
        well: DeviceFrameButtonWell?
    ) {
        self.restRect = restRect
        self.revealedRect = revealedRect
        self.image = image
        self.pressedImage = pressedImage
        self.well = well
    }

    /// The area the cap travels over.
    public var travelRect: ScreenRect {
        let minX = min(restRect.x, revealedRect.x)
        let minY = min(restRect.y, revealedRect.y)
        let maxX = max(restRect.x + restRect.width, revealedRect.x + revealedRect.width)
        let maxY = max(restRect.y + restRect.height, revealedRect.y + revealedRect.height)
        // Both rects are valid, so the union is too.
        return (try? ScreenRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)) ?? restRect
    }
}

/// Where a cap behind the case may show: `image` is opaque where the case is fully transparent,
/// over `rect` (frame pixels, the cap's travel plus room for a rim around it). The case's
/// translucent edge so stays a light outline around the cap instead of darkening it.
public struct DeviceFrameButtonWell: Codable, Sendable, Hashable {
    public let rect: ScreenRect
    public let image: DeviceFrameInlineImage

    public init(rect: ScreenRect, image: DeviceFrameInlineImage) {
        self.rect = rect
        self.image = image
    }
}

/// A hardware button drawn on a frame: where to press it, in frame pixels, and its cap.
public struct DeviceFrameButton: Sendable, Hashable {
    public let button: HardwareButton
    public let rect: ScreenRect
    /// Nil when the cap is baked into the shell or the source draws none.
    public let artwork: DeviceFrameButtonArtwork?

    public init(button: HardwareButton, rect: ScreenRect, artwork: DeviceFrameButtonArtwork? = nil) {
        self.button = button
        self.rect = rect
        self.artwork = artwork
    }
}

public struct PlatformDeviceFrame: Sendable, Hashable {
    /// Geometry from the same authenticated connection used by the live screen epoch.
    public let screenGeometry: ScreenGeometry
    public let frameSize: ScreenPixelSize
    public let displayRect: ScreenRect
    public let cornerRadii: DeviceFrameCornerRadii
    /// Opaque provider revision. It contains no host path and changes with source art/orientation.
    public let sourceRevision: String
    /// Ordered, provider-neutral compositing layers.
    public let layers: [DeviceFrameLayer]
    /// Hardware buttons drawn on this frame, already turned with it.
    public let buttons: [DeviceFrameButton]

    public init(
        screenGeometry: ScreenGeometry,
        frameSize: ScreenPixelSize,
        displayRect: ScreenRect,
        cornerRadii: DeviceFrameCornerRadii,
        sourceRevision: String,
        layers: [DeviceFrameLayer],
        buttons: [DeviceFrameButton] = []
    ) throws {
        guard !layers.isEmpty, layers.count <= DeviceFrameLimits.maximumLayers else {
            throw TrailError(
                code: .invalidArgument,
                message: "A device frame must contain a bounded set of compositing layers."
            )
        }
        guard layers.contains(where: { $0.role != .displayMask }) else {
            throw TrailError(
                code: .invalidArgument,
                message: "A device frame must contain physical shell artwork."
            )
        }
        let normalizedRevision = sourceRevision.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedRevision.isEmpty,
              normalizedRevision.utf8.count <= DeviceFrameLimits.maximumSourceRevisionLength
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "A device frame must declare a bounded source revision."
            )
        }
        let frameWidth = Double(frameSize.width)
        let frameHeight = Double(frameSize.height)
        try DeviceFrameLayer.validate(
            rect: displayRect,
            name: "display",
            width: frameWidth,
            height: frameHeight
        )
        var totalBytes = 0
        for layer in layers {
            try DeviceFrameLayer.validate(
                rect: layer.destinationRect,
                name: "destination",
                width: frameWidth,
                height: frameHeight
            )
            totalBytes += layer.data.count
        }
        guard totalBytes <= DeviceFrameLimits.maximumTotalAssetBytes else {
            throw TrailError(
                code: .invalidArgument,
                message: "The combined device frame layers exceed the bounded payload size."
            )
        }
        let maximumRadius = min(displayRect.width, displayRect.height) / 2
        let radii = [
            cornerRadii.topLeft,
            cornerRadii.topRight,
            cornerRadii.bottomRight,
            cornerRadii.bottomLeft,
        ]
        guard radii.allSatisfy({ $0 <= maximumRadius }) else {
            throw TrailError(
                code: .invalidArgument,
                message: "Device frame corner radii must fit inside the display rectangle."
            )
        }
        self.screenGeometry = screenGeometry
        self.frameSize = frameSize
        self.displayRect = displayRect
        self.cornerRadii = cornerRadii
        self.sourceRevision = normalizedRevision
        self.layers = layers
        for button in buttons {
            try DeviceFrameLayer.validate(
                rect: button.rect,
                name: "button",
                width: frameWidth,
                height: frameHeight
            )
            if let artwork = button.artwork {
                for rect in [artwork.restRect, artwork.revealedRect] + [artwork.well?.rect].compactMap({ $0 }) {
                    try DeviceFrameLayer.validate(
                        rect: rect,
                        name: "button artwork",
                        width: frameWidth,
                        height: frameHeight
                    )
                }
            }
        }
        self.buttons = buttons
    }
}

public struct DeviceFrameSnapshot: Sendable, Hashable {
    public let deviceID: DeviceID
    public let frame: PlatformDeviceFrame
    public let sessionID: String
    public let generation: UInt64
    public let resolvedAtMonotonicNanoseconds: UInt64

    public init(
        deviceID: DeviceID,
        frame: PlatformDeviceFrame,
        sessionID: String,
        generation: UInt64,
        resolvedAtMonotonicNanoseconds: UInt64
    ) {
        self.deviceID = deviceID
        self.frame = frame
        self.sessionID = sessionID
        self.generation = generation
        self.resolvedAtMonotonicNanoseconds = resolvedAtMonotonicNanoseconds
    }
}

/// The authenticated connection that owns the framebuffer also owns its physical frame.
/// Resolution is finite and side-effect free; unavailable host assets return nil.
public protocol DeviceFrameOutputConnection: DeviceSessionConnection {
    func resolveDeviceFrame() async throws -> PlatformDeviceFrame?
}

/// Optional adapter capability: the device's physical shell in its natural portrait orientation,
/// read from host metadata alone (the iOS device type's DeviceKit chrome, the Android AVD skin).
///
/// It needs no Session and no started device, so a client shows the real shell while the device
/// is stopped, booting or still preparing its Session. The Session-scoped
/// `DeviceFrameOutputConnection` stays the authority for the live, rotated shell.
public protocol DeviceShellFrameProvider: Sendable {
    func resolveShellFrame(_ deviceID: DeviceID) async throws -> PlatformDeviceFrame?
}
