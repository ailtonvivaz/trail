import Foundation
import simd

/// A skinned triangle mesh on the CPU: the same linear-blend skinning the renderer applies on the
/// GPU, so a click is mapped through exactly the geometry on screen. (RealityKit's bounds and
/// hit tests ignore skinning.)
public struct FoldSkinnedMesh: Sendable {
    public let positions: [SIMD3<Float>]
    /// `influencesPerVertex` joint indices and weights per vertex.
    public let jointIndices: [Int]
    public let jointWeights: [Float]
    public let influencesPerVertex: Int
    public let triangles: [UInt32]
    /// Texture coordinates (v up), present for screen surfaces.
    public let textureCoordinates: [SIMD2<Float>]?

    public init?(
        positions: [SIMD3<Float>],
        jointIndices: [Int],
        jointWeights: [Float],
        triangles: [UInt32],
        textureCoordinates: [SIMD2<Float>]?
    ) {
        guard !positions.isEmpty,
              jointIndices.count == jointWeights.count,
              jointIndices.count % positions.count == 0,
              triangles.count % 3 == 0,
              triangles.allSatisfy({ Int($0) < positions.count }),
              textureCoordinates.map({ $0.count == positions.count }) ?? true
        else { return nil }
        self.positions = positions
        self.jointIndices = jointIndices
        self.jointWeights = jointWeights
        self.influencesPerVertex = jointIndices.count / positions.count
        self.triangles = triangles
        self.textureCoordinates = textureCoordinates
    }

    /// Concatenates meshes into one triangle soup (texture coordinates dropped).
    public static func merged(_ meshes: [FoldSkinnedMesh]) -> FoldSkinnedMesh? {
        let width = meshes.map(\.influencesPerVertex).max() ?? 0
        var positions: [SIMD3<Float>] = []
        var indices: [Int] = []
        var weights: [Float] = []
        var triangles: [UInt32] = []
        for mesh in meshes {
            let base = UInt32(positions.count)
            positions.append(contentsOf: mesh.positions)
            for vertex in mesh.positions.indices {
                for slot in 0 ..< width {
                    if slot < mesh.influencesPerVertex {
                        indices.append(mesh.jointIndices[vertex * mesh.influencesPerVertex + slot])
                        weights.append(mesh.jointWeights[vertex * mesh.influencesPerVertex + slot])
                    } else {
                        indices.append(0)
                        weights.append(0)
                    }
                }
            }
            triangles.append(contentsOf: mesh.triangles.map { $0 + base })
        }
        return FoldSkinnedMesh(
            positions: positions,
            jointIndices: indices,
            jointWeights: weights,
            triangles: triangles,
            textureCoordinates: nil
        )
    }

    /// Vertex positions in model space for the given per-joint skinning matrices
    /// (joint model transform × inverse bind pose).
    public func skinned(with skin: [simd_float4x4]) -> [SIMD3<Float>] {
        var output = [SIMD3<Float>](repeating: .zero, count: positions.count)
        for vertex in positions.indices {
            let rest = SIMD4<Float>(positions[vertex], 1)
            var accumulated = SIMD4<Float>(repeating: 0)
            var total: Float = 0
            for slot in 0 ..< influencesPerVertex {
                let weight = jointWeights[vertex * influencesPerVertex + slot]
                guard weight > 0 else { continue }
                let joint = jointIndices[vertex * influencesPerVertex + slot]
                guard joint < skin.count else { continue }
                accumulated += weight * (skin[joint] * rest)
                total += weight
            }
            output[vertex] = total > 0
                ? SIMD3(accumulated.x, accumulated.y, accumulated.z) / total
                : positions[vertex]
        }
        return output
    }

    public struct Hit: Sendable {
        public let distance: Float
        public let triangle: Int
        /// Barycentric weights of the triangle's second and third vertices.
        public let barycentric: SIMD2<Float>
    }

    /// The nearest triangle the ray crosses (either side), in the space of `skinnedPositions`.
    public func nearestHit(
        origin: SIMD3<Float>,
        direction: SIMD3<Float>,
        skinnedPositions: [SIMD3<Float>]
    ) -> Hit? {
        var best: Hit?
        hits(in: 0 ..< triangles.count / 3, origin: origin, direction: direction,
             skinnedPositions: skinnedPositions, best: &best, closerThan: .greatestFiniteMagnitude, firstOnly: false)
        return best
    }

    /// Runs of triangles with their bounds, for one set of skinned positions (one pose): a ray
    /// tests a run's box before its triangles. Build it once per pose; a click then costs a few
    /// boxes instead of every triangle of the device (the Duo's body has tens of thousands).
    public struct HitIndex: Sendable {
        static let run = 64
        let lower: [SIMD3<Float>]
        let upper: [SIMD3<Float>]
    }

    public func hitIndex(skinnedPositions: [SIMD3<Float>]) -> HitIndex {
        let count = triangles.count / 3
        var lower: [SIMD3<Float>] = []
        var upper: [SIMD3<Float>] = []
        lower.reserveCapacity(count / HitIndex.run + 1)
        upper.reserveCapacity(count / HitIndex.run + 1)
        var first = 0
        while first < count {
            var low = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
            var high = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
            for index in first * 3 ..< min(first + HitIndex.run, count) * 3 {
                let point = skinnedPositions[Int(triangles[index])]
                low = simd_min(low, point)
                high = simd_max(high, point)
            }
            lower.append(low)
            upper.append(high)
            first += HitIndex.run
        }
        return HitIndex(lower: lower, upper: upper)
    }

    /// The nearest triangle the ray crosses nearer than `closerThan`, through `index` (built
    /// from the same `skinnedPositions`); `firstOnly` stops at any such triangle (occlusion).
    public func nearestHit(
        origin: SIMD3<Float>,
        direction: SIMD3<Float>,
        skinnedPositions: [SIMD3<Float>],
        index: HitIndex,
        closerThan: Float = .greatestFiniteMagnitude,
        firstOnly: Bool = false
    ) -> Hit? {
        let count = triangles.count / 3
        let inverse = SIMD3<Float>(
            Self.inverse(direction.x), Self.inverse(direction.y), Self.inverse(direction.z)
        )
        var best: Hit?
        for run in index.lower.indices {
            let limit = best?.distance ?? closerThan
            let near = (index.lower[run] - origin) * inverse
            let far = (index.upper[run] - origin) * inverse
            let entry = simd_reduce_max(simd_min(near, far))
            let exit = simd_reduce_min(simd_max(near, far))
            guard exit >= max(entry, 0), entry < limit else { continue }
            let first = run * HitIndex.run
            hits(in: first ..< min(first + HitIndex.run, count), origin: origin, direction: direction,
                 skinnedPositions: skinnedPositions, best: &best, closerThan: limit, firstOnly: firstOnly)
            if firstOnly, best != nil { break }
        }
        return best
    }

    /// 1/x that stays finite, so an axis-parallel ray never meets 0 × ∞ in the box test.
    private static func inverse(_ value: Float) -> Float {
        1 / (abs(value) < 1e-12 ? (value < 0 ? -1e-12 : 1e-12) : value)
    }

    private func hits(
        in range: Range<Int>,
        origin: SIMD3<Float>,
        direction: SIMD3<Float>,
        skinnedPositions: [SIMD3<Float>],
        best: inout Hit?,
        closerThan: Float,
        firstOnly: Bool
    ) {
        let epsilon: Float = 1e-9
        for triangle in range {
            let a = skinnedPositions[Int(triangles[triangle * 3])]
            let b = skinnedPositions[Int(triangles[triangle * 3 + 1])]
            let c = skinnedPositions[Int(triangles[triangle * 3 + 2])]
            let edge1 = b - a
            let edge2 = c - a
            let p = simd_cross(direction, edge2)
            let determinant = simd_dot(edge1, p)
            guard abs(determinant) > epsilon else { continue }
            let inverse = 1 / determinant
            let s = origin - a
            let u = simd_dot(s, p) * inverse
            guard u >= 0, u <= 1 else { continue }
            let q = simd_cross(s, edge1)
            let v = simd_dot(direction, q) * inverse
            guard v >= 0, u + v <= 1 else { continue }
            let distance = simd_dot(edge2, q) * inverse
            if distance > 0, distance < (best?.distance ?? closerThan) {
                best = Hit(distance: distance, triangle: triangle, barycentric: [u, v])
                if firstOnly { return }
            }
        }
    }

    /// Least-squares affine map from texture coordinates to positions, for a flat surface:
    /// `fit(uv)` is the position showing that texture coordinate.
    public static func planarFit(
        positions: [SIMD3<Float>],
        textureCoordinates: [SIMD2<Float>]
    ) -> ((SIMD2<Float>) -> SIMD3<Float>)? {
        guard positions.count == textureCoordinates.count, positions.count >= 3 else { return nil }
        // Normal equations over rows [u, v, 1], solved once for x, y and z together.
        var normal = simd_double3x3()
        var right = simd_double3x3()
        for (position, coordinate) in zip(positions, textureCoordinates) {
            let row = SIMD3<Double>(Double(coordinate.x), Double(coordinate.y), 1)
            normal += simd_double3x3(rows: [row * row.x, row * row.y, row * row.z])
            let target = SIMD3<Double>(position)
            right += simd_double3x3(rows: [target * row.x, target * row.y, target * row.z])
        }
        guard abs(normal.determinant) > 1e-12 else { return nil }
        // Rows of `solution` are the coefficients of u, v and 1.
        let solution = normal.inverse * right
        return { coordinate in
            let row = SIMD3<Double>(Double(coordinate.x), Double(coordinate.y), 1)
            return SIMD3<Float>(solution.transpose * row)
        }
    }

    /// The position showing a texture coordinate (v up), found on the triangle that contains it
    /// in texture space; follows the surface across the fold, unlike a planar fit.
    public func position(
        atTextureCoordinate coordinate: SIMD2<Float>,
        skinnedPositions: [SIMD3<Float>]
    ) -> SIMD3<Float>? {
        guard let textureCoordinates else { return nil }
        var triangle = 0
        while triangle * 3 < triangles.count {
            let indices = (0 ..< 3).map { Int(triangles[triangle * 3 + $0]) }
            let a = textureCoordinates[indices[0]]
            let b = textureCoordinates[indices[1]]
            let c = textureCoordinates[indices[2]]
            let denominator = (b.y - c.y) * (a.x - c.x) + (c.x - b.x) * (a.y - c.y)
            if abs(denominator) > 1e-12 {
                let wa = ((b.y - c.y) * (coordinate.x - c.x) + (c.x - b.x) * (coordinate.y - c.y)) / denominator
                let wb = ((c.y - a.y) * (coordinate.x - c.x) + (a.x - c.x) * (coordinate.y - c.y)) / denominator
                let wc = 1 - wa - wb
                if wa >= 0, wb >= 0, wc >= 0 {
                    return skinnedPositions[indices[0]] * wa
                        + skinnedPositions[indices[1]] * wb
                        + skinnedPositions[indices[2]] * wc
                }
            }
            triangle += 1
        }
        return nil
    }

    /// Where a texture coordinate (v up) sits on this mesh: its triangle's three vertices and their
    /// weights. Texture space does not move with the pose, so this is found once and then gives the
    /// posed position at the cost of one weighted sum (`position(of:skinnedPositions:)`).
    public struct TextureAnchor: Sendable, Hashable {
        let indices: SIMD3<Int32>
        let weights: SIMD3<Float>
    }

    public func anchor(atTextureCoordinate coordinate: SIMD2<Float>) -> TextureAnchor? {
        guard let textureCoordinates else { return nil }
        var triangle = 0
        while triangle * 3 < triangles.count {
            let i0 = Int(triangles[triangle * 3]), i1 = Int(triangles[triangle * 3 + 1]), i2 = Int(triangles[triangle * 3 + 2])
            let a = textureCoordinates[i0], b = textureCoordinates[i1], c = textureCoordinates[i2]
            let denominator = (b.y - c.y) * (a.x - c.x) + (c.x - b.x) * (a.y - c.y)
            if abs(denominator) > 1e-12 {
                let wa = ((b.y - c.y) * (coordinate.x - c.x) + (c.x - b.x) * (coordinate.y - c.y)) / denominator
                let wb = ((c.y - a.y) * (coordinate.x - c.x) + (a.x - c.x) * (coordinate.y - c.y)) / denominator
                let wc = 1 - wa - wb
                if wa >= 0, wb >= 0, wc >= 0 {
                    return TextureAnchor(indices: SIMD3(Int32(i0), Int32(i1), Int32(i2)), weights: SIMD3(wa, wb, wc))
                }
            }
            triangle += 1
        }
        return nil
    }

    /// The posed position of an anchor (`anchor(atTextureCoordinate:)`).
    public func position(of anchor: TextureAnchor, skinnedPositions: [SIMD3<Float>]) -> SIMD3<Float>? {
        let i = anchor.indices
        guard Int(max(i.x, max(i.y, i.z))) < skinnedPositions.count else { return nil }
        return skinnedPositions[Int(i.x)] * anchor.weights.x
            + skinnedPositions[Int(i.y)] * anchor.weights.y
            + skinnedPositions[Int(i.z)] * anchor.weights.z
    }

    /// The texture coordinate (v up) at a hit on this mesh.
    public func textureCoordinate(at hit: Hit) -> SIMD2<Float>? {
        guard let textureCoordinates else { return nil }
        let a = textureCoordinates[Int(triangles[hit.triangle * 3])]
        let b = textureCoordinates[Int(triangles[hit.triangle * 3 + 1])]
        let c = textureCoordinates[Int(triangles[hit.triangle * 3 + 2])]
        let w = 1 - hit.barycentric.x - hit.barycentric.y
        return a * w + b * hit.barycentric.x + c * hit.barycentric.y
    }
}
