import CoreGraphics
import Foundation

public enum MirrorDeviceFrameLayerRole: String, Codable, Hashable, Sendable {
    case shellUnderlay = "shell_underlay"
    case shellOverlay = "shell_overlay"
    case displayMask = "display_mask"
}

public enum MirrorDeviceFrameMaskPolarity: String, Codable, Hashable, Sendable {
    case visibleAlpha = "visible_alpha"
    case occludedAlpha = "occluded_alpha"
}

public struct MirrorDeviceFrameCornerRadii: Codable, Hashable, Sendable {
    public let topLeft: CGFloat
    public let topRight: CGFloat
    public let bottomRight: CGFloat
    public let bottomLeft: CGFloat

    public init(topLeft: CGFloat, topRight: CGFloat, bottomRight: CGFloat, bottomLeft: CGFloat) {
        self.topLeft = topLeft
        self.topRight = topRight
        self.bottomRight = bottomRight
        self.bottomLeft = bottomLeft
    }
}

public struct MirrorDeviceFrameLayer: Identifiable, Codable, Hashable, Sendable {
    public let role: MirrorDeviceFrameLayerRole
    public let maskPolarity: MirrorDeviceFrameMaskPolarity?
    public let pixelSize: CGSize
    public let sourceRect: CGRect
    public let destinationRect: CGRect
    public let contentType: String
    public let data: Data
    public let sha256: String

    public var id: String {
        [
            role.rawValue,
            sha256,
            "\(destinationRect.minX),\(destinationRect.minY),\(destinationRect.width),\(destinationRect.height)",
        ].joined(separator: ":")
    }

    public init(
        role: MirrorDeviceFrameLayerRole,
        maskPolarity: MirrorDeviceFrameMaskPolarity?,
        pixelSize: CGSize,
        sourceRect: CGRect,
        destinationRect: CGRect,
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

/// A physical button on the device body. Raw values are the protocol's.
public enum MirrorHardwareButton: String, Codable, Hashable, Sendable, CaseIterable {
    case volumeUp
    case volumeDown
    case power
    case action
    case cameraControl

    /// Resolved in the app's own String Catalog (Trail Desktop, Trail Mobile).
    public var localizedTitle: LocalizedStringResource {
        switch self {
        case .volumeUp: "device.button.volume_up"
        case .volumeDown: "device.button.volume_down"
        case .power: "device.button.power"
        case .action: "device.button.action"
        case .cameraControl: "device.button.camera_control"
        }
    }

    /// What the button does, as an SF Symbol: shown beside it when the pointer comes near.
    public var systemImage: String {
        switch self {
        case .volumeUp: "trail.volume-up"
        case .volumeDown: "trail.volume-down"
        case .power: "trail.side-button"
        case .action: "trail.action-button"
        case .cameraControl: "trail.camera-control"
        }
    }
}

/// A small PNG carried inline with the frame.
public struct MirrorDeviceFrameInlineImage: Codable, Hashable, Sendable {
    public let pixelSize: CGSize
    public let png: Data

    public init(pixelSize: CGSize, png: Data) {
        self.pixelSize = pixelSize
        self.png = png
    }
}

/// A button's cap, drawn apart from the shell: it rests at `restRect` and slides to
/// `revealedRect` under the pointer; `pressedImage` replaces `image` while held. A cap behind the
/// case shows only where `well` is opaque. Rects are in frame pixels.
public struct MirrorDeviceFrameButtonArtwork: Codable, Hashable, Sendable {
    public let restRect: CGRect
    public let revealedRect: CGRect
    public let image: MirrorDeviceFrameInlineImage
    public let pressedImage: MirrorDeviceFrameInlineImage?
    public let well: MirrorDeviceFrameButtonWell?

    public init(
        restRect: CGRect,
        revealedRect: CGRect,
        image: MirrorDeviceFrameInlineImage,
        pressedImage: MirrorDeviceFrameInlineImage?,
        well: MirrorDeviceFrameButtonWell?
    ) {
        self.restRect = restRect
        self.revealedRect = revealedRect
        self.image = image
        self.pressedImage = pressedImage
        self.well = well
    }
}

/// Where a cap behind the case may show: `image` is opaque where the case is fully transparent,
/// over `rect`.
public struct MirrorDeviceFrameButtonWell: Codable, Hashable, Sendable {
    public let rect: CGRect
    public let image: MirrorDeviceFrameInlineImage

    public init(rect: CGRect, image: MirrorDeviceFrameInlineImage) {
        self.rect = rect
        self.image = image
    }
}

/// A hardware button drawn on the frame: where a person presses it, in frame pixels.
public struct MirrorDeviceFrameButton: Codable, Hashable, Sendable, Identifiable {
    public let button: MirrorHardwareButton
    public let rect: CGRect
    /// Optional so a frame cached before button caps still decodes.
    public var artwork: MirrorDeviceFrameButtonArtwork? = nil

    public var id: MirrorHardwareButton { button }

    public init(button: MirrorHardwareButton, rect: CGRect, artwork: MirrorDeviceFrameButtonArtwork? = nil) {
        self.button = button
        self.rect = rect
        self.artwork = artwork
    }
}

public struct MirrorDeviceFrame: Codable, Hashable, Sendable {
    public let revision: String
    public let screenGeometry: MirrorScreenGeometry
    public let frameSize: CGSize
    public let displayRect: CGRect
    public let cornerRadii: MirrorDeviceFrameCornerRadii
    public let layers: [MirrorDeviceFrameLayer]
    /// Optional so a frame cached before hardware buttons still decodes.
    public var buttons: [MirrorDeviceFrameButton]? = nil

    public var hardwareButtons: [MirrorDeviceFrameButton] { buttons ?? [] }

    public var underlays: [MirrorDeviceFrameLayer] {
        layers.filter { $0.role == .shellUnderlay }
    }

    public var overlays: [MirrorDeviceFrameLayer] {
        layers.filter { $0.role == .shellOverlay }
    }

    public var masks: [MirrorDeviceFrameLayer] {
        layers.filter { $0.role == .displayMask }
    }

    public init(
        revision: String,
        screenGeometry: MirrorScreenGeometry,
        frameSize: CGSize,
        displayRect: CGRect,
        cornerRadii: MirrorDeviceFrameCornerRadii,
        layers: [MirrorDeviceFrameLayer],
        buttons: [MirrorDeviceFrameButton]? = nil
    ) {
        self.revision = revision
        self.screenGeometry = screenGeometry
        self.frameSize = frameSize
        self.displayRect = displayRect
        self.cornerRadii = cornerRadii
        self.layers = layers
        self.buttons = buttons
    }
}
