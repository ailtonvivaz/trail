import CoreGraphics

public struct DeviceMirrorLayout: Hashable, Sendable {
    public let scale: CGFloat
    public let frameRect: CGRect
    public let displayRect: CGRect

    /// `margin`: room kept free on each side of the frame, `width` left and right, `height` top
    /// and bottom (the hardware buttons' icons and hover strip live there).
    public init?(frame: MirrorDeviceFrame, availableSize: CGSize, margin: CGSize = .zero) {
        guard frame.frameSize.width.isFinite,
              frame.frameSize.height.isFinite,
              frame.frameSize.width > 0,
              frame.frameSize.height > 0,
              availableSize.width.isFinite,
              availableSize.height.isFinite,
              availableSize.width > 0,
              availableSize.height > 0,
              frame.displayRect.minX.isFinite,
              frame.displayRect.minY.isFinite,
              frame.displayRect.width.isFinite,
              frame.displayRect.height.isFinite,
              frame.displayRect.minX >= 0,
              frame.displayRect.minY >= 0,
              frame.displayRect.width > 0,
              frame.displayRect.height > 0,
              frame.displayRect.maxX <= frame.frameSize.width,
              frame.displayRect.maxY <= frame.frameSize.height
        else { return nil }

        let fitWidth = availableSize.width - 2 * max(0, margin.width)
        let fitHeight = availableSize.height - 2 * max(0, margin.height)
        guard fitWidth > 0, fitHeight > 0 else { return nil }
        let scale = min(
            fitWidth / frame.frameSize.width,
            fitHeight / frame.frameSize.height
        )
        guard scale.isFinite, scale > 0 else { return nil }
        let fittedSize = CGSize(
            width: frame.frameSize.width * scale,
            height: frame.frameSize.height * scale
        )
        let origin = CGPoint(
            x: (availableSize.width - fittedSize.width) / 2,
            y: (availableSize.height - fittedSize.height) / 2
        )
        self.scale = scale
        self.frameRect = CGRect(origin: origin, size: fittedSize)
        self.displayRect = CGRect(
            x: origin.x + frame.displayRect.minX * scale,
            y: origin.y + frame.displayRect.minY * scale,
            width: frame.displayRect.width * scale,
            height: frame.displayRect.height * scale
        )
    }

    public func rect(for layer: MirrorDeviceFrameLayer) -> CGRect {
        map(layer.destinationRect)
    }

    func rect(forFrameRect source: CGRect) -> CGRect {
        map(source)
    }

    /// Maps a frame-space rectangle into the display view's local coordinate space.
    /// Masks use this exact transform so their edges stay aligned with the video and input
    /// surface even when the complete physical frame is letterboxed in the canvas.
    public func displayLocalRect(forFrameRect source: CGRect) -> CGRect {
        let mapped = map(source)
        return mapped.offsetBy(dx: -displayRect.minX, dy: -displayRect.minY)
    }

    private func map(_ source: CGRect) -> CGRect {
        CGRect(
            x: frameRect.minX + source.minX * scale,
            y: frameRect.minY + source.minY * scale,
            width: source.width * scale,
            height: source.height * scale
        )
    }
}
