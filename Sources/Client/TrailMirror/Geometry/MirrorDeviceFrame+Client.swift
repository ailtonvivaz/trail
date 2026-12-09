import CoreGraphics
import TrailClient
import TrailMedia

// TrailClient's wire values as the mirror draws them, for Trail Desktop and Trail Remote alike.

extension MirrorScreenGeometry {
    public init(_ value: ScreenGeometry) {
        let pixelWidth = value.pixelSize?.width
            ?? Int((value.viewportInScreenPoints.width * value.scale).rounded())
        let pixelHeight = value.pixelSize?.height
            ?? Int((value.viewportInScreenPoints.height * value.scale).rounded())
        self.init(
            viewportX: value.viewportInScreenPoints.x,
            viewportY: value.viewportInScreenPoints.y,
            viewportWidth: value.viewportInScreenPoints.width,
            viewportHeight: value.viewportInScreenPoints.height,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            scale: value.scale,
            orientation: value.orientation.rawValue,
            physicalOrientation: value.devicePhysicalOrientation?.rawValue,
            isFoldable: value.display?.isFoldable == true,
            foldPanel: value.display.flatMap { display in
                display.isFoldable ? display.posture.map(FoldPanel.init) : nil
            },
            contentRotation: ScreenContentRotation(
                rawValue: ((value.display?.contentRotation ?? 0) % 4 + 4) % 4
            ) ?? .none,
            cornerRadii: value.cornerRadii.map {
                MirrorScreenCornerRadii(
                    topLeft: $0.topLeft,
                    topRight: $0.topRight,
                    bottomRight: $0.bottomRight,
                    bottomLeft: $0.bottomLeft
                )
            }
        )
    }
}

extension FoldPanel {
    public init(_ posture: DevicePosture) {
        self = switch posture {
        case .folded: .cover
        case .unfolded: .inner
        }
    }
}

extension FoldPoseName {
    public init(_ pose: DevicePose) {
        self = switch pose {
        case .closed: .closed
        case .tent: .tent
        case .laptop: .laptop
        case .book: .book
        case .open: .open
        }
    }
}

extension DevicePose {
    public init(_ pose: FoldPoseName) {
        self = switch pose {
        case .closed: .closed
        case .tent: .tent
        case .laptop: .laptop
        case .book: .book
        case .open: .open
        }
    }
}

extension MirrorDeviceFrame {
    public init(_ value: DeviceFrame) {
        self.init(
            revision: value.revision,
            screenGeometry: MirrorScreenGeometry(value.screenGeometry),
            frameSize: CGSize(
                width: CGFloat(value.frameSize.width),
                height: CGFloat(value.frameSize.height)
            ),
            displayRect: CGRect(
                x: value.displayRect.x,
                y: value.displayRect.y,
                width: value.displayRect.width,
                height: value.displayRect.height
            ),
            cornerRadii: MirrorDeviceFrameCornerRadii(
                topLeft: CGFloat(value.cornerRadii.topLeft),
                topRight: CGFloat(value.cornerRadii.topRight),
                bottomRight: CGFloat(value.cornerRadii.bottomRight),
                bottomLeft: CGFloat(value.cornerRadii.bottomLeft)
            ),
            layers: value.layers.map { layer in
                let role: MirrorDeviceFrameLayerRole = switch layer.role {
                case .shellUnderlay: .shellUnderlay
                case .shellOverlay: .shellOverlay
                case .displayMask: .displayMask
                }
                let maskPolarity: MirrorDeviceFrameMaskPolarity? = switch layer.maskPolarity {
                case .visibleAlpha: .visibleAlpha
                case .occludedAlpha: .occludedAlpha
                case nil: nil
                }
                return MirrorDeviceFrameLayer(
                    role: role,
                    maskPolarity: maskPolarity,
                    pixelSize: CGSize(
                        width: CGFloat(layer.pixelSize.width),
                        height: CGFloat(layer.pixelSize.height)
                    ),
                    sourceRect: CGRect(
                        x: layer.sourceRect.x,
                        y: layer.sourceRect.y,
                        width: layer.sourceRect.width,
                        height: layer.sourceRect.height
                    ),
                    destinationRect: CGRect(
                        x: layer.destinationRect.x,
                        y: layer.destinationRect.y,
                        width: layer.destinationRect.width,
                        height: layer.destinationRect.height
                    ),
                    contentType: layer.contentType,
                    data: layer.data,
                    sha256: layer.sha256
                )
            },
            buttons: value.buttons.compactMap { button in
                MirrorHardwareButton(rawValue: button.button.rawValue).map {
                    MirrorDeviceFrameButton(
                        button: $0,
                        rect: CGRect(button.rect),
                        artwork: button.artwork.map { artwork in
                            MirrorDeviceFrameButtonArtwork(
                                restRect: CGRect(artwork.restRect),
                                revealedRect: CGRect(artwork.revealedRect),
                                image: MirrorDeviceFrameInlineImage(artwork.image),
                                pressedImage: artwork.pressedImage.map(MirrorDeviceFrameInlineImage.init),
                                well: artwork.well.map {
                                    MirrorDeviceFrameButtonWell(
                                        rect: CGRect($0.rect),
                                        image: MirrorDeviceFrameInlineImage($0.image)
                                    )
                                }
                            )
                        }
                    )
                }
            }
        )
    }
}

extension MirrorDeviceFrameInlineImage {
    public init(_ value: DeviceFrameInlineImage) {
        self.init(
            pixelSize: CGSize(width: value.pixelSize.width, height: value.pixelSize.height),
            png: value.png
        )
    }
}

extension CGRect {
    init(_ value: ScreenRect) {
        self.init(x: value.x, y: value.y, width: value.width, height: value.height)
    }
}
