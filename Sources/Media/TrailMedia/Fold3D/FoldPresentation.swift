import CoreGraphics
import Foundation
import simd

/// The half of the device that keeps its place while the other half follows the hinge.
public enum FoldReferenceHalf: String, Codable, CaseIterable, Hashable, Sendable {
    case left
    case middle
    case right

    /// How much of the fold turns the whole model: the clip keeps the right half still, so
    /// keeping the left half still turns the model by the whole fold, the middle by half of it.
    public var foldTurnShare: Double {
        switch self {
        case .left: 1
        case .middle: 0.5
        case .right: 0
        }
    }

    /// Nearly closed, the right half (the cover's) stays still so the lit cover keeps facing the
    /// camera; further open, both halves turn about the hinge.
    public static let automaticRightBelowDegrees = 45.0

    /// The tent stands on both halves' edges (the middle); the laptop rests on its base (the
    /// right half). Other placements follow the angle. `holding` is the device's orientation:
    /// the tent turned from its own is shown as the folded device opening (`tentShowsFolded`).
    public static func automatic(
        hingeAngle: Double,
        placement: FoldPoseName? = nil,
        holding: String? = nil
    ) -> FoldReferenceHalf {
        if let held = held(by: placement, holding: holding) { return held }
        return hingeAngle < automaticRightBelowDegrees ? .right : .middle
    }

    private static func held(by placement: FoldPoseName?, holding: String?) -> FoldReferenceHalf? {
        switch placement {
        case .tent: FoldPresentation.tentShowsFolded(holding: holding) ? .right : .middle
        case .laptop: .right
        default: nil
        }
    }

    /// The share of the fold that turns the whole model with no half chosen: the right half's
    /// (none) nearly closed, the middle's (half) further open, eased across `automaticBlend`
    /// around `automaticRightBelowDegrees` instead of switching there. A pure function of the
    /// angle, so the model never jumps under a drag and the edge grip can tell where the edge
    /// will be drawn at any angle.
    /// The tent and the laptop hold their own half at any angle (`automatic`).
    public static func automaticShare(
        hingeAngle: Double,
        placement: FoldPoseName? = nil,
        holding: String? = nil
    ) -> Double {
        if let held = held(by: placement, holding: holding) { return held.foldTurnShare }
        let low = automaticRightBelowDegrees - automaticBlendDegrees / 2
        let t = min(max((hingeAngle - low) / automaticBlendDegrees, 0), 1)
        let eased = t * t * (3 - 2 * t)
        return right.foldTurnShare + (middle.foldTurnShare - right.foldTurnShare) * eased
    }

    public static let automaticBlendDegrees = 30.0
}

/// How a pose places the whole device in front of the fixed camera, from the neutral pose (open
/// flat, inner screen facing the camera, hinge vertical; X right, Y up, Z toward the viewer).
///
/// The turn about the view axis is never free: it is the device's physical orientation, read live
/// from the device, so the model always holds the device the way the guest draws its screen (as
/// Device Hub does). `orientation` is the orientation the pose holds the device in; X and Y only
/// change the point of view and are applied after it (X, then Y).
public struct FoldSceneRotation: Codable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var reference: FoldReferenceHalf
    /// The hinge angle the pose is tuned to; the device is driven there after reaching the
    /// pose. Nil keeps the daemon's preset.
    public var hingeAngle: Double?
    /// The physical orientation the pose holds the device in; the device is driven there after
    /// reaching the pose. Nil keeps the daemon's preset.
    public var orientation: String?

    public init(
        x: Double,
        y: Double,
        reference: FoldReferenceHalf,
        hingeAngle: Double? = nil,
        orientation: String? = nil
    ) {
        self.x = x
        self.y = y
        self.reference = reference
        self.hingeAngle = hingeAngle
        self.orientation = orientation
    }

    /// The placement with the device held in `physicalOrientation` (unknown reads as portrait).
    public func quaternion(holding physicalOrientation: String?) -> simd_quatf {
        let roll = physicalOrientation.flatMap(Self.screenAngle) ?? 0
        return Self.rotation(y, axis: [0, 1, 0]) * Self.rotation(x, axis: [1, 0, 0])
            * Self.rotation(roll, axis: [0, 0, 1])
    }

    /// Counterclockwise turn on screen of each orientation, from upright.
    public static func screenAngle(_ orientation: String) -> Double? {
        switch orientation {
        case "portrait": 0
        case "landscapeLeft": 90
        case "portraitUpsideDown": 180
        case "landscapeRight": -90
        default: nil
        }
    }

    private static func rotation(_ degrees: Double, axis: SIMD3<Float>) -> simd_quatf {
        simd_quatf(angle: Float(degrees * .pi / 180), axis: axis)
    }
}

/// How the 3D mirror shows the device at an instant. Every value interpolates continuously, so
/// any change (hinge, orientation, pose) animates as one sweep.
public struct FoldPose: Equatable, Sendable {
    /// 180 = flat open, 0 = closed.
    public var hingeAngle: Double
    public var scene: simd_quatf
    /// `FoldReferenceHalf.foldTurnShare`, interpolated.
    public var foldTurnShare: Double

    public init(hingeAngle: Double, rotation: FoldSceneRotation, holding physicalOrientation: String?) {
        self.hingeAngle = hingeAngle
        self.scene = rotation.quaternion(holding: physicalOrientation)
        self.foldTurnShare = rotation.reference.foldTurnShare
    }

    public init(hingeAngle: Double, scene: simd_quatf, foldTurnShare: Double) {
        self.hingeAngle = hingeAngle
        self.scene = scene
        self.foldTurnShare = foldTurnShare
    }

    public func interpolated(to target: FoldPose, fraction: Double) -> FoldPose {
        let t = min(max(fraction, 0), 1)
        return FoldPose(
            hingeAngle: hingeAngle + (target.hingeAngle - hingeAngle) * t,
            scene: simd_slerp(scene, target.scene, Float(t)),
            foldTurnShare: foldTurnShare + (target.foldTurnShare - foldTurnShare) * t
        )
    }

    public static func == (lhs: FoldPose, rhs: FoldPose) -> Bool {
        lhs.hingeAngle == rhs.hingeAngle
            && lhs.foldTurnShare == rhs.foldTurnShare
            && lhs.scene.vector == rhs.scene.vector
    }
}

public enum FoldPresentation {
    /// Whether the other panel's picture (`companion`, drawn during a fold) goes dark now. It
    /// does once it stopped drawing for `idleLimit`, unless the stream already shows it, the
    /// fold says it is the lit one, or the hinge angle points to it (e.g. a CLI fold before the
    /// fold topic catches up): the stream switches to that panel only once it settles, and
    /// blanking its picture meanwhile left the mirror black (async-state findings 0e). The hinge
    /// only hints for `hingeHintLimit` of idleness: held sideways the guest can keep the cover lit
    /// with the hinge open, and the inner picture must not stay up forever then.
    public static func blanksIdleCompanion(
        _ companion: FoldPanel,
        shown: FoldPanel?,
        litByFold: FoldPanel?,
        hingeAngle: Double? = nil,
        idleSeconds: Double,
        idleLimit: Double,
        hingeHintLimit: Double = 4
    ) -> Bool {
        let impliedByHinge: FoldPanel? = idleSeconds > hingeHintLimit ? nil : hingeAngle.flatMap { angle in
            if angle <= 10 { return .cover }
            if angle >= 90 { return .inner }
            return nil
        }
        return companion != shown
            && companion != litByFold
            && companion != impliedByHinge
            && idleSeconds > idleLimit
    }

    /// Whether an upright frame of `width`×`height` pictures the panel whose buffer is
    /// `pixelWidth`×`pixelHeight`. The iPhone Duo streams the native buffer itself; an Android
    /// stream is the panel resampled down (the Emulator scales its frame into a 1600-pixel bound),
    /// so a frame matches at any downscale that keeps the panel's shape. The
    /// two panels of a foldable differ in shape, so the shape still tells them apart.
    public static func frame(width: Int, height: Int, pictures pixelWidth: Int, _ pixelHeight: Int) -> Bool {
        guard width > 0, height > 0, pixelWidth > 0, pixelHeight > 0 else { return false }
        if abs(width - pixelWidth) <= 2, abs(height - pixelHeight) <= 2 { return true }
        let scale = width >= height
            ? Double(width) / Double(pixelWidth)
            : Double(height) / Double(pixelHeight)
        guard scale < 1 else { return false }
        return abs(Double(pixelWidth) * scale - Double(width)) <= 8
            && abs(Double(pixelHeight) * scale - Double(height)) <= 8
    }

    /// The tent's three-quarter view is tuned for the way the tent pose holds the device, and
    /// turned half round it is the same tent upside down; a quarter turn from it shows as the
    /// folded device does (the lit cover square to the camera), opened to the tent's angle.
    public static func tentShowsFolded(holding: String?) -> Bool {
        tentQuarterTurns(holding: holding).map { $0 % 2 != 0 } ?? false
    }

    /// Quarter turns counterclockwise on screen from the tent's own orientation to `holding`.
    public static func tentQuarterTurns(holding: String?) -> Int? {
        guard let angle = holding.flatMap(FoldSceneRotation.screenAngle),
              let own = FoldSceneRotation.screenAngle(FoldPoseName.tent.presetOrientation)
        else { return nil }
        return ((Int(((angle - own) / 90).rounded()) % 4) + 4) % 4
    }

    /// A hinge reading within this distance of flat or closed rests there; the sensor reports
    /// a few tenths of a degree of noise.
    public static let restToleranceDegrees = 1.5

    public static func snappedHingeAngle(_ angle: Double?, panel: FoldPanel) -> Double {
        let measured = min(max(angle ?? (panel == .inner ? 180 : 0), 0), 180)
        if measured >= 180 - restToleranceDegrees { return 180 }
        if measured <= restToleranceDegrees { return 0 }
        return measured
    }

    /// `pose`, or its counterpart when it shows the other panel: the tent and the laptop are the
    /// standing poses of each panel, closed and open the flat ones.
    public static func placement(_ pose: FoldPoseName, showing panel: FoldPanel) -> FoldPoseName {
        guard pose.presetPanel != panel else { return pose }
        switch pose {
        case .tent: return .laptop
        case .laptop: return .tent
        case .closed: return .open
        case .book, .open: return .closed
        }
    }

    /// The pose a snapped hinge angle rests in when no pose is named: closed at 0°, open at 180°
    /// (held any way). Nil in between.
    public static func restingPose(hingeAngle: Double, keeping current: FoldPoseName?) -> FoldPoseName? {
        switch hingeAngle {
        case 0: .closed
        case 180: .open
        default: nil
        }
    }

    /// The model's rotation in the scene. The fold clip keeps the right half still with the
    /// inner face toward model +y and the hinge along model z; turning about the hinge by the
    /// reference's share of the fold keeps the reference half in place; the base turn faces
    /// model +y to the camera with the panel's top (model −z) up; then the pose's placement.
    public static func modelRotation(_ pose: FoldPose) -> simd_quatf {
        let fold = 180 - pose.hingeAngle
        return pose.scene
            * rotation(90, axis: [1, 0, 0])
            * rotation(fold * pose.foldTurnShare, axis: [0, 0, 1])
    }

    /// Quarter turns that bring an upright stream frame onto the panel's texture. A panel's
    /// texture is laid out as its upright frame in the panel's rest pose (cover: closed; inner:
    /// flat, hinge vertical), where the iPhone Duo's inner native buffer needs one clockwise turn
    /// (`FoldDeviceModel.mounting`).
    public static func textureRotation(
        panel: FoldPanel,
        contentRotation: ScreenContentRotation,
        device: FoldDeviceModel
    ) -> ScreenContentRotation {
        let turns = ((device.mounting(panel) - contentRotation.rawValue) % 4 + 4) % 4
        return ScreenContentRotation(rawValue: turns) ?? .none
    }

    /// Whether the live frame under `contentRotation` is the upright frame turned half way. An
    /// iOS panel's frame is laid out upright only when the interface turns a quarter (the shape
    /// changes); turned half way it keeps the panel's native buffer, the interface upside down in
    /// it. The turn still holds for the upright points (touches, highlights, input).
    public static func pictureIsHalfTurned(
        contentRotation: ScreenContentRotation,
        device: FoldDeviceModel
    ) -> Bool {
        !device.picturesAreUpright && contentRotation == .clockwise180
    }

    /// Quarter turns that bring a picture of `panel` that is not the live lit frame (the
    /// companion stream, a recorded segment) onto its texture. A device whose pictures are all
    /// upright (`picturesAreUpright`, Android) turns by the content rotation the panel reported
    /// (`reportedContentRotation`), never by the picture's shape: the Pixel Fold's inner panel is
    /// nearly square either way, and its native layout taken for upright turns it twice. The
    /// iPhone Duo's picture is told by its shape: a landscape one is the inner panel laid out
    /// upright, any other the panel's native buffer.
    public static func pictureRotation(
        panel: FoldPanel,
        width: Int,
        height: Int,
        reportedContentRotation: ScreenContentRotation?,
        device: FoldDeviceModel
    ) -> ScreenContentRotation {
        let contentRotation: ScreenContentRotation = device.picturesAreUpright
            ? reportedContentRotation ?? .none
            : width > height ? .clockwise90 : .none
        return textureRotation(panel: panel, contentRotation: contentRotation, device: device)
    }

    /// The way the device must be shown for `panel`'s interface to read upright: the guest
    /// reports `contentRotation` = the panel's mounting plus the turn its interface follows. An
    /// app that keeps one landscape draws the same way held either side; the physical
    /// orientation would then show it upside down (iPhone Duo, Xcode 27.2: the cover reports
    /// `rot270` in landscape left and right alike).
    public static func interfaceOrientation(
        panel: FoldPanel,
        contentRotation: ScreenContentRotation,
        device: FoldDeviceModel
    ) -> String {
        switch ((contentRotation.rawValue - device.mounting(panel)) % 4 + 4) % 4 {
        case 1: "landscapeRight"
        case 2: "portraitUpsideDown"
        case 3: "landscapeLeft"
        default: "portrait"
        }
    }


    /// The upright frame point shown at `texturePoint` (both normalized, top-left origin) once
    /// the frame is turned clockwise by `rotation` onto the texture.
    public static func framePoint(
        forTexturePoint texturePoint: CGPoint,
        rotation: ScreenContentRotation
    ) -> CGPoint {
        switch rotation {
        case .none:
            texturePoint
        case .clockwise90:
            CGPoint(x: texturePoint.y, y: 1 - texturePoint.x)
        case .clockwise180:
            CGPoint(x: 1 - texturePoint.x, y: 1 - texturePoint.y)
        case .counterClockwise90:
            CGPoint(x: 1 - texturePoint.y, y: texturePoint.x)
        }
    }

    /// The inverse of `framePoint(forTexturePoint:rotation:)`: where an upright frame point lies
    /// on the panel's texture.
    public static func texturePoint(
        forFramePoint framePoint: CGPoint,
        rotation: ScreenContentRotation
    ) -> CGPoint {
        switch rotation {
        case .none:
            framePoint
        case .clockwise90:
            CGPoint(x: 1 - framePoint.y, y: framePoint.x)
        case .clockwise180:
            CGPoint(x: 1 - framePoint.x, y: 1 - framePoint.y)
        case .counterClockwise90:
            CGPoint(x: framePoint.y, y: 1 - framePoint.x)
        }
    }

    private static func rotation(_ degrees: Double, axis: SIMD3<Float>) -> simd_quatf {
        simd_quatf(angle: Float(degrees * .pi / 180), axis: axis)
    }
}
