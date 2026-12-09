import Foundation
import simd

/// Where each pose shows the device, fixed: tuned by eye on iPhone Duo.
/// Nothing here is saved or edited at run time; a change is a code change.
@MainActor
public final class FoldSceneTuning {
    public static let shared = FoldSceneTuning()

    public init() {}

    public static let defaults: [FoldPoseName: FoldSceneRotation] = [
        .closed: FoldSceneRotation(x: 0, y: 0, reference: .right, hingeAngle: 0),
        .open: FoldSceneRotation(x: 0, y: 0, reference: .right, hingeAngle: 180),
        // Tent, laptop and book were tuned by eye on iPhone Duo in the Fold 3D inspector.
        // Tent faces the lit cover panel three-quarters on, so the fold still reads. Tuned with
        // the device held in its physical orientation (landscape-left); held by the interface
        // instead, the turn differs by 180° and the camera half faces the viewer.
        .tent: FoldSceneRotation(x: 90, y: -150, reference: .middle, hingeAngle: 50),
        // Held landscape-left as Device Hub's laptop: the inner panel's tall interface never
        // turns upside down, so landscape-right showed it inverted.
        .laptop: FoldSceneRotation(x: 0, y: 0, reference: .right, hingeAngle: 110),
        .book: FoldSceneRotation(x: 0, y: 0, reference: .middle, hingeAngle: 130),
    ]

    public func rotation(for pose: FoldPoseName) -> FoldSceneRotation {
        Self.defaults[pose] ?? FoldSceneRotation(x: 0, y: 0, reference: .right)
    }

    /// The placement `pose` is shown in with the device held in `holding`; the tent's X and Y
    /// read as the folded device's a quarter turn from its own orientation (`scene`).
    public func placement(for pose: FoldPoseName, holding: String?) -> FoldSceneRotation {
        var rotation = rotation(for: pose)
        if pose == .tent, FoldPresentation.tentShowsFolded(holding: holding) {
            let folded = self.rotation(for: .closed)
            rotation.x = folded.x
            rotation.y = folded.y
        }
        return rotation
    }

    /// Where `pose` places the device held in `holding`, always the way the device is held so
    /// the screen reads as the guest draws it. Half round from its own orientation the tent is
    /// its tuned view upside down; a quarter round it is the folded device's view
    /// (`FoldPresentation.tentShowsFolded`).
    public func scene(for pose: FoldPoseName, holding: String?) -> simd_quatf {
        guard pose == .tent, let turns = FoldPresentation.tentQuarterTurns(holding: holding), turns == 2 else {
            return placement(for: pose, holding: holding).quaternion(holding: holding)
        }
        let own = rotation(for: pose).quaternion(holding: FoldPoseName.tent.presetOrientation)
        return simd_quatf(angle: .pi, axis: [0, 0, 1]) * own
    }
}
