import Foundation
import RealityKit
import simd

/// Triangles of one material on one rigid part, built on the CPU: the same vertices go to
/// RealityKit (`meshDescriptor`) and to the click mapping (`skinnedMesh`, one joint per part).
struct FoldMeshBuilder {
    private(set) var positions: [SIMD3<Float>] = []
    private(set) var normals: [SIMD3<Float>] = []
    private(set) var textureCoordinates: [SIMD2<Float>] = []
    private(set) var triangles: [UInt32] = []

    var isEmpty: Bool { triangles.isEmpty }

    mutating func vertex(_ position: SIMD3<Float>, normal: SIMD3<Float>, uv: SIMD2<Float> = .zero) -> UInt32 {
        positions.append(position)
        normals.append(simd_length(normal) > 0 ? simd_normalize(normal) : normal)
        textureCoordinates.append(uv)
        return UInt32(positions.count - 1)
    }

    /// One triangle, wound so its front faces the way its vertices' normals point (RealityKit
    /// culls back faces); a degenerate one is dropped.
    mutating func triangle(_ a: UInt32, _ b: UInt32, _ c: UInt32) {
        let pa = positions[Int(a)], pb = positions[Int(b)], pc = positions[Int(c)]
        let face = simd_cross(pb - pa, pc - pa)
        guard simd_length(face) > 1e-10 else { return }
        let normal = normals[Int(a)] + normals[Int(b)] + normals[Int(c)]
        if simd_dot(face, normal) >= 0 {
            triangles += [a, b, c]
        } else {
            triangles += [a, c, b]
        }
    }

    /// Triangles already wound (indices of vertices added before), kept as given.
    mutating func appendTriangles(_ indices: [UInt32]) {
        precondition(indices.count % 3 == 0 && indices.allSatisfy { Int($0) < positions.count })
        triangles += indices
    }

    /// A band between two rings of equal length (closed loops).
    mutating func band(
        _ first: [(position: SIMD3<Float>, normal: SIMD3<Float>)],
        _ second: [(position: SIMD3<Float>, normal: SIMD3<Float>)]
    ) {
        precondition(first.count == second.count)
        let a = first.map { vertex($0.position, normal: $0.normal) }
        let b = second.map { vertex($0.position, normal: $0.normal) }
        for index in a.indices {
            let next = (index + 1) % a.count
            triangle(a[index], a[next], b[next])
            triangle(a[index], b[next], b[index])
        }
    }

    /// A flat convex loop, fanned from its centroid.
    mutating func cap(_ loop: [SIMD3<Float>], normal: SIMD3<Float>, uv: (SIMD3<Float>) -> SIMD2<Float> = { _ in .zero }) {
        guard loop.count >= 3 else { return }
        let center = loop.reduce(SIMD3<Float>.zero, +) / Float(loop.count)
        let middle = vertex(center, normal: normal, uv: uv(center))
        let ring = loop.map { vertex($0, normal: normal, uv: uv($0)) }
        for index in ring.indices {
            triangle(middle, ring[index], ring[(index + 1) % ring.count])
        }
    }

    func meshDescriptor(name: String) -> MeshDescriptor {
        var descriptor = MeshDescriptor(name: name)
        descriptor.positions = MeshBuffers.Positions(positions)
        descriptor.normals = MeshBuffers.Normals(normals)
        descriptor.textureCoordinates = MeshBuffers.TextureCoordinates(textureCoordinates)
        descriptor.primitives = .triangles(triangles)
        return descriptor
    }

    /// The same triangles on `joint`, for the CPU click mapping.
    func skinnedMesh(joint: Int, keepsTextureCoordinates: Bool) -> FoldSkinnedMesh? {
        FoldSkinnedMesh(
            positions: positions,
            jointIndices: Array(repeating: joint, count: positions.count),
            jointWeights: Array(repeating: 1, count: positions.count),
            triangles: triangles,
            textureCoordinates: keepsTextureCoordinates ? textureCoordinates : nil
        )
    }
}

/// A rounded rectangle in the model's x–z plane (the device's face), with its own radius per
/// corner. One side may be the hinge side: offsets (`inset`) never move it, so the two halves
/// keep meeting at the hinge line.
struct FoldOutline {
    enum Side { case minX, maxX }

    var minX: Float
    var maxX: Float
    var minZ: Float
    var maxZ: Float
    /// Corner radii: (minX, minZ), (maxX, minZ), (maxX, maxZ), (minX, maxZ).
    var radii: SIMD4<Float>
    var hinge: Side?

    static let segmentsPerCorner = 14

    /// The outline moved inward by `outer` on the free sides and by `hinge` on the hinge side.
    func inset(_ outer: Float, hinge hingeInset: Float = 0) -> FoldOutline {
        var copy = self
        copy.minX += hinge == .minX ? hingeInset : outer
        copy.maxX -= hinge == .maxX ? hingeInset : outer
        copy.minZ += outer
        copy.maxZ -= outer
        let limit = max(min(copy.maxX - copy.minX, copy.maxZ - copy.minZ) / 2, 0)
        func shrink(_ radius: Float, touchesHinge: Bool) -> Float {
            min(max(radius - (touchesHinge ? max(outer, hingeInset) : outer), 0), limit)
        }
        copy.radii = SIMD4(
            shrink(radii[0], touchesHinge: hinge == .minX),
            shrink(radii[1], touchesHinge: hinge == .maxX),
            shrink(radii[2], touchesHinge: hinge == .maxX),
            shrink(radii[3], touchesHinge: hinge == .minX)
        )
        return copy
    }

    /// Points around the outline with their outward normal in x–z and how much of that normal
    /// faces the hinge side (1 on the hinge edge), the same count for every inset.
    func points(y: Float) -> [(position: SIMD3<Float>, normal: SIMD2<Float>, hingeShare: Float)] {
        let corners: [(center: SIMD2<Float>, start: Float)] = [
            ([minX + radii[0], minZ + radii[0]], .pi),
            ([maxX - radii[1], minZ + radii[1]], 1.5 * .pi),
            ([maxX - radii[2], maxZ - radii[2]], 0),
            ([minX + radii[3], maxZ - radii[3]], 0.5 * .pi),
        ]
        var result: [(SIMD3<Float>, SIMD2<Float>, Float)] = []
        for (index, corner) in corners.enumerated() {
            let radius = radii[index]
            for step in 0 ... Self.segmentsPerCorner {
                let angle = corner.start + Float(step) / Float(Self.segmentsPerCorner) * (.pi / 2)
                let normal = SIMD2<Float>(cos(angle), sin(angle))
                let point = corner.center + normal * radius
                let hingeShare: Float = switch hinge {
                case .minX: max(-normal.x, 0)
                case .maxX: max(normal.x, 0)
                case nil: 0
                }
                result.append((SIMD3(point.x, y, point.y), normal, hingeShare))
            }
        }
        return result
    }

    func loop(y: Float) -> [SIMD3<Float>] {
        points(y: y).map(\.position)
    }
}
