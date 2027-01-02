import CoreGraphics
import Foundation
import TrailMedia

public struct ScreenCoordinateTransform: Hashable, Sendable {
    public let sourceSize: CGSize
    public let viewportSize: CGSize
    public let rotation: ScreenContentRotation
    /// The frame is the upright screen turned half way (an iOS panel's native buffer under an
    /// upside-down interface): device points, which are upright, turn half way to meet it.
    public let frameIsHalfTurned: Bool
    public let fittedRect: CGRect

    public init?(
        sourceSize: CGSize,
        viewportSize: CGSize,
        rotation: ScreenContentRotation = .none,
        frameIsHalfTurned: Bool = false
    ) {
        guard sourceSize.width > 0,
              sourceSize.height > 0,
              viewportSize.width > 0,
              viewportSize.height > 0,
              sourceSize.width.isFinite,
              sourceSize.height.isFinite,
              viewportSize.width.isFinite,
              viewportSize.height.isFinite
        else { return nil }

        self.sourceSize = sourceSize
        self.viewportSize = viewportSize
        self.rotation = rotation
        self.frameIsHalfTurned = frameIsHalfTurned
        let oriented = rotation.swapsAxes
            ? CGSize(width: sourceSize.height, height: sourceSize.width)
            : sourceSize
        let scale = min(viewportSize.width / oriented.width, viewportSize.height / oriented.height)
        let fitted = CGSize(width: oriented.width * scale, height: oriented.height * scale)
        self.fittedRect = CGRect(
            x: (viewportSize.width - fitted.width) / 2,
            y: (viewportSize.height - fitted.height) / 2,
            width: fitted.width,
            height: fitted.height
        )
    }

    public func normalizedDevicePoint(fromViewPoint point: CGPoint) -> CGPoint? {
        guard fittedRect.contains(point), fittedRect.width > 0, fittedRect.height > 0 else {
            return nil
        }
        let displayed = CGPoint(
            x: (point.x - fittedRect.minX) / fittedRect.width,
            y: (point.y - fittedRect.minY) / fittedRect.height
        )
        return halfTurnedIfNeeded(inverseRotate(displayed))
    }

    public func viewPoint(fromNormalizedDevicePoint point: CGPoint) -> CGPoint {
        let displayed = rotate(halfTurnedIfNeeded(point))
        return CGPoint(
            x: fittedRect.minX + displayed.x * fittedRect.width,
            y: fittedRect.minY + displayed.y * fittedRect.height
        )
    }

    public func viewRect(fromNormalizedDeviceRect rect: CGRect) -> CGRect {
        let corners = [
            CGPoint(x: rect.minX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.minX, y: rect.maxY),
            CGPoint(x: rect.maxX, y: rect.maxY),
        ].map(viewPoint(fromNormalizedDevicePoint:))
        let xs = corners.map(\.x)
        let ys = corners.map(\.y)
        guard let minX = xs.min(), let maxX = xs.max(),
              let minY = ys.min(), let maxY = ys.max()
        else { return .zero }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    public func normalizedDeviceRect(
        fromScreenPointRect rect: CGRect,
        screenGeometry: MirrorScreenGeometry
    ) -> CGRect? {
        Self.normalizedDeviceRect(fromScreenPointRect: rect, screenGeometry: screenGeometry)
    }

    public static func normalizedDeviceRect(
        fromScreenPointRect rect: CGRect,
        screenGeometry: MirrorScreenGeometry
    ) -> CGRect? {
        guard screenGeometry.viewportWidth > 0, screenGeometry.viewportHeight > 0 else { return nil }
        let normalized = CGRect(
            x: (rect.minX - screenGeometry.viewportX) / screenGeometry.viewportWidth,
            y: (rect.minY - screenGeometry.viewportY) / screenGeometry.viewportHeight,
            width: rect.width / screenGeometry.viewportWidth,
            height: rect.height / screenGeometry.viewportHeight
        )
        guard normalized.minX.isFinite, normalized.minY.isFinite,
              normalized.width.isFinite, normalized.height.isFinite
        else { return nil }
        return normalized
    }

    /// Between a frame point and an upright device point: the same both ways.
    private func halfTurnedIfNeeded(_ point: CGPoint) -> CGPoint {
        frameIsHalfTurned ? CGPoint(x: 1 - point.x, y: 1 - point.y) : point
    }

    private func rotate(_ point: CGPoint) -> CGPoint {
        switch rotation {
        case .none:
            point
        case .clockwise90:
            CGPoint(x: 1 - point.y, y: point.x)
        case .clockwise180:
            CGPoint(x: 1 - point.x, y: 1 - point.y)
        case .counterClockwise90:
            CGPoint(x: point.y, y: 1 - point.x)
        }
    }

    private func inverseRotate(_ point: CGPoint) -> CGPoint {
        switch rotation {
        case .none:
            point
        case .clockwise90:
            CGPoint(x: point.y, y: 1 - point.x)
        case .clockwise180:
            CGPoint(x: 1 - point.x, y: 1 - point.y)
        case .counterClockwise90:
            CGPoint(x: 1 - point.y, y: point.x)
        }
    }
}

public enum ScreenOrientationReconciler {
    /// The turn of an upright picture inside a device that turns whole between upright and one
    /// quarter clockwise: a wide picture belongs to the device on its side, so it is turned back
    /// by that quarter and stands upright once the device's own turn is added.
    public static func bareScreenRotation(stream: MirrorStreamGeometry) -> ScreenContentRotation {
        stream.width > stream.height ? .counterClockwise90 : .none
    }

    /// How the mirror turns the streamed picture onto the view. The interface's turn comes from
    /// the stream when it declares one: it belongs to the frames on screen, while
    /// the screen geometry is a separate read that lands before or after the frames of a turn.
    public static func pictureRotation(
        stream: MirrorStreamGeometry,
        screen: MirrorScreenGeometry?,
        shellTurns: Int?,
        isAndroid: Bool,
        isFoldable foldability: Bool? = nil
    ) -> ScreenContentRotation {
        var screen = screen
        if let declared = stream.contentRotation {
            screen?.contentRotation = declared
        }
        var rotation = Self.rotation(stream: stream, screen: screen)
        // The stream's turn stands without a screen read (a stream that opens turned).
        // Before any screen read the device's shell tells whether it folds: a foldable never
        // takes the single panel's turn.
        let isFoldable = screen?.isFoldable ?? foldability ?? false
        if let shellTurns, !isFoldable,
           let contentRotation = stream.contentRotation ?? screen?.contentRotation {
            let behind = (shellTurns - contentRotation.rawValue + 4) % 4
            if isAndroid {
                // An Android panel streams its interface upright and its shell is the panel at
                // rest: the interface's turn is the whole of it (an upside-down interface too,
                // which the reconciler would otherwise turn a second time).
                rotation = ScreenContentRotation(rawValue: behind) ?? rotation
            } else {
                rotation = ScreenContentRotation(rawValue: (rotation.rawValue + behind) % 4) ?? rotation
            }
        }
        return rotation
    }

    /// Whether the streamed frame is the upright screen turned half way: an iOS panel's frame is
    /// laid out upright only when the interface turns a quarter (its shape changes), so under an
    /// upside-down interface it is the panel's native buffer. Android streams its interface upright.
    public static func frameIsHalfTurned(
        stream: MirrorStreamGeometry,
        screen: MirrorScreenGeometry?,
        isAndroid: Bool
    ) -> Bool {
        guard !isAndroid, let screen,
              stream.width == screen.pixelWidth, stream.height == screen.pixelHeight
        else { return false }
        return (stream.contentRotation ?? screen.contentRotation) == .clockwise180
    }

    public static func rotation(
        stream: MirrorStreamGeometry,
        screen: MirrorScreenGeometry?
    ) -> ScreenContentRotation {
        guard let screen else { return .none }
        if stream.width == screen.pixelWidth, stream.height == screen.pixelHeight {
            // Upright already, unless the interface itself is upside down; the device turned
            // upside down tells only when the guest reports no turn of its own (an app that
            // keeps landscape is streamed upright on a device held upside down).
            if screen.contentRotation == .clockwise180 { return .clockwise180 }
            // A single display's device turns whole (`HeldDeviceView`), screen and all.
            guard screen.contentRotation == .none, screen.isFoldable else { return .none }
            return screen.physicalOrientation == "portraitUpsideDown" ? .clockwise180 : .none
        }
        guard stream.width == screen.pixelHeight, stream.height == screen.pixelWidth else {
            return .none
        }
        // The panel's native buffer: `contentRotation` clockwise quarter turns bring it upright,
        // the interface's own turn when the guest reports it (an app that keeps landscape stays
        // sideways on a device turned upside down).
        if screen.contentRotation.swapsAxes {
            return screen.contentRotation
        }
        // Held sideways, the interface turned the other way: landscape-left draws the native
        // buffer a quarter turn counter-clockwise from upright.
        switch screen.physicalOrientation {
        case "landscapeLeft": return .counterClockwise90
        case "landscapeRight": return .clockwise90
        case "portraitUpsideDown": return .clockwise180
        default: return .none
        }
    }
}
