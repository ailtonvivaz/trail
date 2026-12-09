import CoreGraphics
import Foundation
import TrailMedia
import simd

/// A free turn of the 3D model by hand (a drag on the background, the trackpad's rotate): the
/// placement it started from and how far the hand has gone. It never rests: let go, the device
/// goes to the nearest official placement (`FoldTurnSnap`).
public struct FoldTurn: Sendable {
    public let start: simd_quatf
    public var pan: CGSize = .zero
    /// Degrees, counterclockwise on screen.
    public var roll: Double = 0
    public var panning = false
    public var rolling = false

    public init(start: simd_quatf) {
        self.start = start
    }

    /// Degrees of turn for each point dragged: a drag across a typical mirror turns about half
    /// a turn, so the hand both spins the device fast and places it finely.
    public static let degreesPerPoint = 0.5

    /// The placement under the hand: dragging right turns the near face right (about the view's
    /// Y axis), dragging down turns the top toward the viewer (about X), the trackpad's rotate
    /// turns it about the view axis; all in view space, after where the turn started.
    public var scene: simd_quatf {
        let yaw = Double(pan.width) * Self.degreesPerPoint
        let pitch = Double(pan.height) * Self.degreesPerPoint
        return Self.rotation(roll, axis: [0, 0, 1])
            * Self.rotation(yaw, axis: [0, 1, 0])
            * Self.rotation(pitch, axis: [1, 0, 0])
            * start
    }

    private static func rotation(_ degrees: Double, axis: SIMD3<Float>) -> simd_quatf {
        simd_quatf(angle: Float(degrees * .pi / 180), axis: axis)
    }
}

/// Where a turn lets go to: an official placement (5 poses — open tall reads as open wide — × 4
/// orientations × 3 fixed halves, or the automatic half), at the hinge angle the device is at.
/// The hinge never moves.
public struct FoldTurnSnap: Equatable, Sendable {
    public var placement: FoldPoseName
    public var orientation: String
    /// Nil keeps the automatic half.
    public var fixedHalf: FoldReferenceHalf?
    /// How far the model turns from where the hand left it, in degrees.
    public var degrees: Double

    public init(placement: FoldPoseName, orientation: String, fixedHalf: FoldReferenceHalf?, degrees: Double) {
        self.placement = placement
        self.orientation = orientation
        self.fixedHalf = fixedHalf
        self.degrees = degrees
    }

    public static let placements: [FoldPoseName] = FoldPoseName.allCases
    public static let orientations = ["portrait", "landscapeLeft", "portraitUpsideDown", "landscapeRight"]

    /// The official placement whose model lies nearest `turned` (the whole model's rotation,
    /// fold included), among the poses of the lit panel and those that show its screen
    /// (`showsScreen`; a placement on the
    /// device's edge or back is never one to rest in, so with none showing it, the nearest). Placements that look the same (every pose but the tent faces the camera)
    /// go to the one already shown, else the one whose tuned angle is nearest the hinge; and a
    /// look the current orientation or half already gives keeps them.
    public static func nearest(
        to turned: FoldPose,
        rotations: (FoldPoseName, String) -> FoldSceneRotation,
        scene: (FoldPoseName, String) -> simd_quatf,
        current: (placement: FoldPoseName?, orientation: String?, fixedHalf: FoldReferenceHalf?),
        litPanel: FoldPanel? = nil,
        showsScreen: (FoldPose) -> Bool = { _ in true }
    ) -> FoldTurnSnap? {
        let target = FoldPresentation.modelRotation(turned)
        let halves: [FoldReferenceHalf?] = [nil] + FoldReferenceHalf.allCases.map(Optional.some)
        var ranked: [(snap: FoldTurnSnap, pose: FoldPose, cost: Double)] = []
        // A pose shows its own panel (the tent stands on the lit cover): with the other one lit
        // it would face the dark side.
        for placement in placements where litPanel.map({ placement.presetPanel == $0 }) ?? true {
            for orientation in orientations {
                let rotation = rotations(placement, orientation)
                let poseBias = placement == current.placement
                    ? 0
                    : 0.01 + abs((rotation.hingeAngle ?? turned.hingeAngle) - turned.hingeAngle) / 180 * 0.01
                for half in halves {
                    let share = half?.foldTurnShare
                        ?? FoldReferenceHalf.automaticShare(
                            hingeAngle: turned.hingeAngle,
                            placement: placement,
                            holding: orientation
                        )
                    let candidate = FoldPose(
                        hingeAngle: turned.hingeAngle,
                        scene: scene(placement, orientation),
                        foldTurnShare: share
                    )
                    let degrees = angle(between: FoldPresentation.modelRotation(candidate), and: target)
                    let cost = degrees + poseBias
                        + (orientation == current.orientation ? 0 : 0.02)
                        + (half == current.fixedHalf ? 0 : 0.03)
                    let snap = FoldTurnSnap(placement: placement, orientation: orientation, fixedHalf: half, degrees: degrees)
                    ranked.append((snap, candidate, cost))
                }
            }
        }
        // Nearest first; the screen test (costly: it casts rays) runs only until one shows it.
        ranked.sort { $0.cost < $1.cost }
        return (ranked.first { showsScreen($0.pose) } ?? ranked.first)?.snap
    }

    /// The turn between two rotations, in degrees (0...180).
    public static func angle(between a: simd_quatf, and b: simd_quatf) -> Double {
        Double(acos(min(abs(simd_dot(a.vector, b.vector)), 1)) * 2) * 180 / .pi
    }
}
