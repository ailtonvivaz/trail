import Foundation

/// Public, provider-neutral physical device artwork resolved by `traild`.
///
/// The value is fully materialized: product layers receive bytes and geometry only, never a
/// host path, a daemon URL, or a platform-specific frame source.
/// A hardware button drawn on the frame: where a person presses it, in frame pixels.
public struct DeviceFrameButton: Hashable, Sendable {
    public let button: HardwareButton
    public let rect: ScreenRect
    /// The cap, drawn apart from the shell; nil when it is baked into the shell.
    public let artwork: DeviceFrameButtonArtwork?

    public init(button: HardwareButton, rect: ScreenRect, artwork: DeviceFrameButtonArtwork? = nil) {
        self.button = button
        self.rect = rect
        self.artwork = artwork
    }
}

/// A small PNG carried inline with the frame.
public struct DeviceFrameInlineImage: Hashable, Sendable {
    public let pixelSize: ScreenPixelSize
    public let png: Data

    public init(pixelSize: ScreenPixelSize, png: Data) {
        self.pixelSize = pixelSize
        self.png = png
    }
}

/// A button's cap: it rests at `restRect` and slides to `revealedRect` under the pointer;
/// `pressedImage` replaces `image` while held. A cap behind the case shows only where `well` is
/// opaque. Rects are in frame pixels.
public struct DeviceFrameButtonArtwork: Hashable, Sendable {
    public let restRect: ScreenRect
    public let revealedRect: ScreenRect
    public let image: DeviceFrameInlineImage
    public let pressedImage: DeviceFrameInlineImage?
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

}

/// Where a cap behind the case may show: `image` is opaque where the case is fully transparent,
/// over `rect` (frame pixels).
public struct DeviceFrameButtonWell: Hashable, Sendable {
    public let rect: ScreenRect
    public let image: DeviceFrameInlineImage

    public init(rect: ScreenRect, image: DeviceFrameInlineImage) {
        self.rect = rect
        self.image = image
    }
}

public struct DeviceFrame: Hashable, Sendable {
    public let deviceID: String
    /// The live Session behind a rotated frame; `nil` for the Session-less portrait shell of a
    /// stopped, booting or not-yet-ready device.
    public let sessionID: String?
    public let generation: UInt64?
    public let resolvedAtMonotonicNanoseconds: UInt64
    public let sourceRevision: String
    /// Content-addressed revision of the canonical descriptor and every layer digest.
    public let revision: String
    public let screenGeometry: ScreenGeometry
    public let frameSize: ScreenPixelSize
    public let displayRect: ScreenRect
    public let cornerRadii: DeviceFrameCornerRadii
    /// Ordered compositing layers. Draw in this order; product code never switches by platform.
    public let layers: [DeviceFrameLayer]
    /// Hardware buttons on the frame; empty when the source declares none.
    public let buttons: [DeviceFrameButton]
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String?,
        generation: UInt64?,
        resolvedAtMonotonicNanoseconds: UInt64,
        sourceRevision: String,
        revision: String,
        screenGeometry: ScreenGeometry,
        frameSize: ScreenPixelSize,
        displayRect: ScreenRect,
        cornerRadii: DeviceFrameCornerRadii,
        layers: [DeviceFrameLayer],
        buttons: [DeviceFrameButton] = [],
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.resolvedAtMonotonicNanoseconds = resolvedAtMonotonicNanoseconds
        self.sourceRevision = sourceRevision
        self.revision = revision
        self.screenGeometry = screenGeometry
        self.frameSize = frameSize
        self.displayRect = displayRect
        self.cornerRadii = cornerRadii
        self.layers = layers
        self.buttons = buttons
        self.metadata = metadata
    }
}

public enum DeviceFrameLayerRole: String, Codable, Hashable, Sendable, CaseIterable {
    case shellUnderlay = "shell_underlay"
    case shellOverlay = "shell_overlay"
    case displayMask = "display_mask"
}

public enum DeviceFrameMaskPolarity: String, Codable, Hashable, Sendable, CaseIterable {
    case visibleAlpha = "visible_alpha"
    case occludedAlpha = "occluded_alpha"
}

public struct DeviceFrameCornerRadii: Codable, Hashable, Sendable {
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

/// A single real-art layer. `data` is validated against `sha256` before this value is returned.
public struct DeviceFrameLayer: Hashable, Sendable {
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
        maskPolarity: DeviceFrameMaskPolarity?,
        pixelSize: ScreenPixelSize,
        sourceRect: ScreenRect,
        destinationRect: ScreenRect,
        contentType: String,
        data: Data,
        sha256: String
    ) {
        self.role = role
        self.maskPolarity = maskPolarity
        self.pixelSize = pixelSize
        self.sourceRect = sourceRect
        self.destinationRect = destinationRect
        self.contentType = contentType
        self.data = data
        self.sha256 = sha256
    }
}
