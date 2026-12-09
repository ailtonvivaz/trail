import Foundation
import RealityKit
import simd

/// A physical button a fold model carries.
public enum FoldButton: String, CaseIterable, Hashable, Sendable {
    case volumeUp
    case volumeDown
    case power
    case cameraControl
}

/// How a model's button moves: one joint of the skeleton, pushed in by the model's own press clip.
/// The mirror slides it out of the body when the pointer comes near and pushes it in on a press,
/// as Device Hub does, by moving that joint along the press.
public struct FoldButtonRig {
    public let button: FoldButton
    /// The joint the press clip moves.
    public let joint: Int
    /// How far the press clip takes the joint, in its parent's space, at the deepest frame.
    public let pressTranslation: SIMD3<Float>
    /// The body's vertices that ride the joint, in bind space: skinned by `skin[joint]` they are
    /// the button as drawn.
    public let vertices: [SIMD3<Float>]
    /// Out of the body (against the press), in bind space, one unit long.
    public let outward: SIMD3<Float>
    /// How deep the model's own press goes, in model units.
    public var pressDepth: Float { simd_length(pressTranslation) }
    /// The buttons that sit together (the volume rocker) share a cluster: reaching for one
    /// brings them all out.
    public let cluster: Int

    public init(
        button: FoldButton,
        joint: Int,
        pressTranslation: SIMD3<Float>,
        vertices: [SIMD3<Float>],
        outward: SIMD3<Float>,
        cluster: Int
    ) {
        self.button = button
        self.joint = joint
        self.pressTranslation = pressTranslation
        self.vertices = vertices
        self.outward = outward
        self.cluster = cluster
    }
}

/// A button as the last pose put it, in scene space.
public struct FoldButtonPlacement {
    public let button: FoldButton
    public let cluster: Int
    /// The button's vertices (a few hundred), for its outline on screen.
    public let points: [SIMD3<Float>]
    public let center: SIMD3<Float>
    /// Out of the body, one unit long.
    public let outward: SIMD3<Float>
}

extension FoldButtonRig {
    /// The rigs of a skinned body whose joints `clips` move: for each button, the joint that
    /// moves farthest over its clip (frames in model order, one `[Transform]` per sample), the
    /// vertices weighted mostly to it, and the press direction. Buttons whose presses run the same
    /// way and sit within `clusterReach` (model units) of each other share a cluster.
    static func rigs(
        clips: [FoldButton: [[Transform]]],
        body: FoldSkinnedMesh,
        skinMatrices: ([Transform]) -> [simd_float4x4],
        clusterReach: Float
    ) -> [FoldButtonRig] {
        var rigs: [FoldButtonRig] = []
        var taken = Set<Int>()
        for button in FoldButton.allCases {
            guard let frames = clips[button], let first = frames.first, frames.count > 1 else { continue }
            // The joint that travels farthest from where the clip starts.
            var best: (joint: Int, frame: Int, distance: Float)?
            for joint in first.indices where !taken.contains(joint) {
                for (index, frame) in frames.enumerated() where joint < frame.count {
                    let distance = simd_distance(frame[joint].translation, first[joint].translation)
                    if distance > (best?.distance ?? 0) { best = (joint, index, distance) }
                }
            }
            guard let best, best.distance > 1e-5 else { continue }
            taken.insert(best.joint)
            let vertices = dominantVertices(of: best.joint, in: body)
            guard !vertices.isEmpty else { continue }
            let rest = skinMatrices(first)[best.joint]
            let pressed = skinMatrices(frames[best.frame])[best.joint]
            let centroid = vertices.reduce(SIMD3<Float>.zero, +) / Float(vertices.count)
            let restPoint = (rest * SIMD4(centroid, 1)).xyz
            let pressedPoint = (pressed * SIMD4(centroid, 1)).xyz
            // Model-space push at the clip's pose, back into bind space through the rest skin.
            let push = rest.inverse * SIMD4(restPoint - pressedPoint, 0)
            guard simd_length(push.xyz) > 1e-6 else { continue }
            rigs.append(FoldButtonRig(
                button: button,
                joint: best.joint,
                pressTranslation: frames[best.frame][best.joint].translation - first[best.joint].translation,
                vertices: vertices,
                outward: simd_normalize(push.xyz),
                cluster: rigs.count
            ))
        }
        // Clusters: same way out, close together.
        var clustered = rigs
        for index in clustered.indices {
            for other in clustered.indices where other < index {
                let a = clustered[index], b = clustered[other]
                let centerA = a.vertices.reduce(SIMD3<Float>.zero, +) / Float(a.vertices.count)
                let centerB = b.vertices.reduce(SIMD3<Float>.zero, +) / Float(b.vertices.count)
                if simd_dot(a.outward, b.outward) > 0.9, simd_distance(centerA, centerB) < clusterReach {
                    clustered[index] = FoldButtonRig(
                        button: a.button,
                        joint: a.joint,
                        pressTranslation: a.pressTranslation,
                        vertices: a.vertices,
                        outward: a.outward,
                        cluster: b.cluster
                    )
                    break
                }
            }
        }
        return clustered
    }

    private static func dominantVertices(of joint: Int, in body: FoldSkinnedMesh) -> [SIMD3<Float>] {
        let width = body.influencesPerVertex
        return body.positions.indices.compactMap { vertex in
            var weight: Float = 0
            var total: Float = 0
            for slot in 0 ..< width {
                let value = body.jointWeights[vertex * width + slot]
                total += value
                if body.jointIndices[vertex * width + slot] == joint { weight += value }
            }
            return total > 0 && weight / total > 0.5 ? body.positions[vertex] : nil
        }
    }
}

extension SIMD4 where Scalar == Float {
    var xyz: SIMD3<Float> { SIMD3(x, y, z) }
}
