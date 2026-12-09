#if canImport(AppKit)
import AppKit

/// The color RealityKit's materials take on this platform.
typealias FoldMaterialColor = NSColor
#else
import UIKit

/// The color RealityKit's materials take on this platform.
typealias FoldMaterialColor = UIColor

extension UIColor {
    /// sRGB components, as AppKit's `FoldMaterialColor(srgbRed:green:blue:alpha:)` takes them.
    convenience init(srgbRed red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat) {
        self.init(red: red, green: green, blue: blue, alpha: alpha)
    }
}
#endif
import CoreGraphics
import Foundation
import ImageIO
import TrailLogging
import RealityKit
import simd

public enum AndroidFoldModelError: Error, Equatable, Sendable {
    case artUnreadable(String)
    case meshFailed
}

/// An Android book-fold device (Pixel Fold, Pixel 9 Pro Fold) as a rigid model: two chamfered slabs turning
/// about the hinge axis with a spine between them, each face textured with the official skin art
/// (`AndroidFoldModelSpec`). The inner screen is the two halves' surfaces cut short of the hinge
/// line and, between them, a crease band that bends with the fold (`creaseBand`), so the display
/// reads as one surface with every column once. Model space and units are the iPhone Duo's (`FoldModel`), so the scene,
/// light, camera framing, poses and click mapping are the same code.
@MainActor
public final class AndroidFoldModel: FoldModel {
    public var device: FoldDeviceModel { spec.device }
    public let spec: AndroidFoldModelSpec
    public let root = Entity()
    public let meshSpace = Entity()
    public let screens: [FoldPanel: FoldSkinnedMesh]
    public let body: FoldSkinnedMesh
    /// The finish the body shows now (`AndroidFoldModelSpec.finish(_:)`).
    public private(set) var shell: FoldShellColor

    /// Joints of the CPU meshes: the right half stays still, the left half folds, the spine
    /// turns by half the fold between them.
    enum Joint: Int { case right = 0, left = 1, spine = 2 }

    private let left = Entity()
    private let right = Entity()
    private let spine = Entity()
    private var screenEntities: [FoldPanel: [ModelEntity]] = [:]
    /// The inner display's crease: its rest mesh, posed on the CPU at every hinge angle.
    private let crease: Geometry.CreaseBand
    private let creaseEntity: ModelEntity
    private var creasePosedAngle: Double?
    /// The crease band as last posed, for the click mapping: it covers the line where the two
    /// halves' click surfaces part once the device folds.
    private var posedCrease: FoldSkinnedMesh?
    /// The entities in the body's finish, by surface, so a finish change recolors them.
    private var finishEntities: [Surface: [ModelEntity]] = [:]
    private let geometry: Geometry

    public convenience init(spec: AndroidFoldModelSpec, skinDirectory: URL, shell: FoldShellColor = .light) async throws {
        // Decoding and cutting the art walks every pixel of both faces: seconds in a Debug build.
        // Off the main actor, so the canvas and its notices keep drawing while the model loads.
        let glass = try await Self.preparedGlass(spec: spec, skinDirectory: skinDirectory)
        try await self.init(spec: spec, glass: glass, shell: shell)
    }

    /// The model from art already prepared by `preparedGlass` (immutable and `Sendable`, so tests
    /// can prepare it once and build a fresh model from it each time).
    init(spec: AndroidFoldModelSpec, glass: (cover: GlassArt, inner: GlassArt), shell: FoldShellColor) async throws {
        self.spec = spec
        self.shell = shell
        let geometry = Geometry(spec)
        self.geometry = geometry
        let (coverGlass, innerGlass) = glass
        let finish = FinishMaterials(spec.finish(shell))
        let materials = try await Materials(coverArt: coverGlass, innerArt: innerGlass)

        var parts: [Part] = []
        parts += geometry.half(.right, materials: materials, finish: finish)
        parts += geometry.half(.left, materials: materials, finish: finish)
        parts.append(geometry.spinePart(material: finish.rim))
        crease = geometry.creaseBand()
        parts += geometry.cameraIsland(finish: finish, materials: materials)

        root.scale = SIMD3(repeating: 0.01)
        root.addChild(meshSpace)
        for entity in [right, left, spine] { meshSpace.addChild(entity) }

        var bodyParts: [FoldSkinnedMesh] = []
        var screenMeshes: [FoldPanel: [FoldSkinnedMesh]] = [:]
        let creaseMesh: MeshResource
        do {
            creaseMesh = try MeshResource.generate(from: [crease.rest.meshDescriptor(name: "inner-crease")])
        } catch {
            MediaLog.render.error(
                "Android fold mesh failed part=inner-crease error=\(error: error)"
            )
            throw AndroidFoldModelError.meshFailed
        }
        creaseEntity = ModelEntity(mesh: creaseMesh, materials: [materials.screen])
        creaseEntity.name = "inner-crease"
        meshSpace.addChild(creaseEntity)
        screenEntities[.inner, default: []].append(creaseEntity)

        for part in parts where !part.builder.isEmpty {
            let cpu = part.mapsClicks
                ? part.builder.skinnedMesh(joint: part.joint.rawValue, keepsTextureCoordinates: part.panel != nil)
                : nil
            if let cpu { bodyParts.append(cpu) }
            if let panel = part.panel, let cpu { screenMeshes[panel, default: []].append(cpu) }
            guard part.draws else { continue }
            let mesh: MeshResource
            do {
                mesh = try MeshResource.generate(from: [part.builder.meshDescriptor(name: part.name)])
            } catch {
                MediaLog.render.error(
                    "Android fold mesh failed part=\(part.name, privacy: .private) error=\(error: error)"
                )
                throw AndroidFoldModelError.meshFailed
            }
            let entity = ModelEntity(mesh: mesh, materials: [part.material])
            entity.name = part.name
            if let surface = part.surface { finishEntities[surface, default: []].append(entity) }
            switch part.joint {
            case .right: right.addChild(entity)
            case .left: left.addChild(entity)
            case .spine: spine.addChild(entity)
            }
            if let panel = part.panel { screenEntities[panel, default: []].append(entity) }
        }
        var screens: [FoldPanel: FoldSkinnedMesh] = [:]
        for (panel, meshes) in screenMeshes {
            screens[panel] = Self.mergedKeepingTextureCoordinates(meshes)
        }
        guard let body = FoldSkinnedMesh.merged(bodyParts), screens[.inner] != nil, screens[.cover] != nil else {
            throw AndroidFoldModelError.meshFailed
        }
        self.screens = screens
        self.body = body
        _ = pose(hingeAngle: 180)
        MediaLog.render.info(
            "Android fold model ready skin=\(spec.skinName, privacy: .private) parts=\(parts.count, privacy: .public) triangles=\(body.triangles.count / 3, privacy: .public) finish=\(spec.finish(shell).name, privacy: .private)"
        )
    }

    // MARK: FoldModel

    public func pose(hingeAngle: Double) -> [simd_float4x4] {
        let skin = geometry.skin(hingeAngle: hingeAngle)
        left.transform = Transform(matrix: skin[Joint.left.rawValue])
        spine.transform = Transform(matrix: skin[Joint.spine.rawValue])
        poseCrease(hingeAngle: hingeAngle, skin: skin)
        return skin
    }

    /// The crease band at `hingeAngle` (`CreaseBand.posed`): its edges stay on the halves' cut
    /// edges and its pixels run on from theirs.
    private func poseCrease(hingeAngle: Double, skin: [simd_float4x4]) {
        guard creasePosedAngle != hingeAngle else { return }
        creasePosedAngle = hingeAngle
        let posed = crease.posed(left: skin[Joint.left.rawValue])
        posedCrease = FoldSkinnedMesh(
            positions: posed.positions,
            jointIndices: Array(repeating: 0, count: posed.positions.count),
            jointWeights: Array(repeating: 1, count: posed.positions.count),
            triangles: posed.triangles,
            textureCoordinates: posed.textureCoordinates
        )
        let descriptor = posed.meshDescriptor(name: "inner-crease")
        do {
            creaseEntity.model?.mesh = try MeshResource.generate(from: [descriptor])
        } catch {
            // The band keeps its previous shape; the halves still draw.
            MediaLog.render.debug(
                "Android fold crease pose failed hinge=\(hingeAngle, privacy: .public) error=\(error: error)"
            )
        }
    }

    public func posedScreen(_ panel: FoldPanel) -> FoldSkinnedMesh? {
        panel == .inner ? posedCrease : nil
    }

    public func setScreenMaterial(_ material: any RealityKit.Material, for panel: FoldPanel) {
        for entity in screenEntities[panel] ?? [] {
            entity.model?.materials = [material]
        }
    }

    /// Recolors the body (rim, back, camera island) in the `shell` finish: Obsidian on a dark
    /// Mac, Porcelain on a light one; the screens, glass and camera details keep theirs.
    public func applyFinish(_ shell: FoldShellColor) {
        guard shell != self.shell else { return }
        self.shell = shell
        let finish = FinishMaterials(spec.finish(shell))
        for (surface, entities) in finishEntities {
            for entity in entities { entity.model?.materials = [finish[surface]] }
        }
        MediaLog.render.debug("Android fold finish=\(self.spec.finish(shell).name, privacy: .private)")
    }

    // MARK: Art

    /// Both faces' glass, prepared off the main actor (`init`).
    nonisolated static func preparedGlass(
        spec: AndroidFoldModelSpec,
        skinDirectory: URL
    ) async throws -> (cover: GlassArt, inner: GlassArt) {
        let cover = try glassArt(art(skinDirectory.appendingPathComponent(spec.cover.art)), face: spec.cover)
        let inner = try glassArt(art(skinDirectory.appendingPathComponent(spec.inner.art)), face: spec.inner)
        return (cover, inner)
    }

    nonisolated private static func art(_ url: URL) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { throw AndroidFoldModelError.artUnreadable(url.lastPathComponent) }
        return image
    }

    /// RGBA8 (premultiplied, sRGB) pixels of `image`, top row first.
    nonisolated private static func pixels(_ image: CGImage) -> (bytes: [UInt8], width: Int, height: Int)? {
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? (bytes, width, height) : nil
    }

    /// A face's glass: the skin art as color and, apart, its opacity (RealityKit reads opacity
    /// from a texture's first channel, not from the color's alpha).
    struct GlassArt: Sendable {
        let color: CGImage
        let opacity: CGImage
    }

    /// The face art as the glass shows it: opaque everywhere but the display's hole (corners and
    /// camera hole included, as the skin draws them), the clear margins around the device left
    /// black, as the bezel: the glass edge never shows the inside of the body, whatever the finish.
    nonisolated static func glassArt(_ image: CGImage, face: AndroidFoldModelSpec.Face) throws -> GlassArt {
        guard var (bytes, width, height) = pixels(image) else {
            throw AndroidFoldModelError.artUnreadable(face.art)
        }
        let columns = Int(face.screenX) ..< Int(face.screenX + face.screenWidth)
        let rows = Int(face.screenY) ..< Int(face.screenY + face.screenHeight)
        let fill: [UInt8] = [0, 0, 0]
        for y in 0 ..< height {
            for x in 0 ..< width {
                let index = (y * width + x) * 4
                let inside = rows.contains(y) && columns.contains(x)
                if inside {
                    // The display's hole: clear or opaque, never a blend (alpha test).
                    if bytes[index + 3] < 128 { bytes[index + 3] = 0 } else { Self.unpremultiplyOpaque(&bytes, index) }
                } else if bytes[index + 3] < 255 {
                    let alpha = Double(bytes[index + 3]) / 255
                    for channel in 0 ..< 3 {
                        bytes[index + channel] = UInt8(min(255, Double(bytes[index + channel]) + Double(fill[channel]) * (1 - alpha)))
                    }
                    bytes[index + 3] = 255
                }
            }
        }
        var mask = [UInt8](repeating: 0, count: width * height)
        for pixel in mask.indices {
            mask[pixel] = bytes[pixel * 4 + 3]
            // The hole's color never shows; keep it black so filtering at its edge stays dark.
            if mask[pixel] == 0 { bytes[pixel * 4] = 0; bytes[pixel * 4 + 1] = 0; bytes[pixel * 4 + 2] = 0 }
            bytes[pixel * 4 + 3] = 255
        }
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let color = bytes.withUnsafeMutableBytes { buffer -> CGImage? in
            CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            )?.makeImage()
        }
        let opacity = mask.withUnsafeMutableBytes { buffer -> CGImage? in
            CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            )?.makeImage()
        }
        guard let color, let opacity else { throw AndroidFoldModelError.artUnreadable(face.art) }
        return GlassArt(color: color, opacity: opacity)
    }

    nonisolated private static func unpremultiplyOpaque(_ bytes: inout [UInt8], _ index: Int) {
        let alpha = Double(bytes[index + 3]) / 255
        guard alpha < 1, alpha > 0 else { return }
        for channel in 0 ..< 3 {
            bytes[index + channel] = UInt8(min(255, Double(bytes[index + channel]) / alpha))
        }
        bytes[index + 3] = 255
    }

    private static func mergedKeepingTextureCoordinates(_ meshes: [FoldSkinnedMesh]) -> FoldSkinnedMesh? {
        var positions: [SIMD3<Float>] = []
        var joints: [Int] = []
        var weights: [Float] = []
        var triangles: [UInt32] = []
        var coordinates: [SIMD2<Float>] = []
        for mesh in meshes {
            let base = UInt32(positions.count)
            positions += mesh.positions
            joints += mesh.jointIndices
            weights += mesh.jointWeights
            coordinates += mesh.textureCoordinates ?? Array(repeating: .zero, count: mesh.positions.count)
            triangles += mesh.triangles.map { $0 + base }
        }
        return FoldSkinnedMesh(
            positions: positions,
            jointIndices: joints,
            jointWeights: weights,
            triangles: triangles,
            textureCoordinates: coordinates
        )
    }
}

// MARK: - Materials

extension AndroidFoldModel {
    /// The surfaces in the body's finish.
    enum Surface: Hashable { case rim, back, island }

    /// The body in one finish: the same color on the satin aluminium rim, the frosted back glass
    /// and the camera island, each with its own sheen.
    @MainActor
    struct FinishMaterials {
        let rim: PhysicallyBasedMaterial
        let back: PhysicallyBasedMaterial
        let island: PhysicallyBasedMaterial

        init(_ finish: AndroidFoldModelSpec.Finish) {
            let color = FoldMaterialColor(srgbRed: finish.body.x, green: finish.body.y, blue: finish.body.z, alpha: 1)
            func material(metallic: Float, roughness: Float, specular: Float = 0.5) -> PhysicallyBasedMaterial {
                var material = PhysicallyBasedMaterial()
                material.baseColor = .init(tint: color)
                material.metallic = .init(floatLiteral: metallic)
                material.roughness = .init(floatLiteral: roughness)
                material.specular = .init(floatLiteral: specular)
                // Set either way: a finish without glow must clear the light one's (RealityKit
                // kept it on a body switched back to dark, which then rendered light).
                material.emissiveColor = .init(color: finish.glow > 0 ? color : .black)
                material.emissiveIntensity = Float(finish.glow)
                return material
            }
            // Satin aluminium, frosted glass, and a glossy island: on the photos the island reads
            // lighter than an Obsidian back (76 vs 47) and a hair darker than a Porcelain one.
            rim = material(metallic: 0.45, roughness: 0.4)
            back = material(metallic: 0, roughness: 0.6, specular: 0.4)
            island = material(metallic: 0.1, roughness: 0.22, specular: 1.0)
        }

        subscript(_ surface: Surface) -> PhysicallyBasedMaterial {
            switch surface {
            case .rim: rim
            case .back: back
            case .island: island
            }
        }
    }

    @MainActor
    struct Materials {
        let coverGlass: PhysicallyBasedMaterial
        let innerGlass: PhysicallyBasedMaterial
        let screen: UnlitMaterial
        let backing: UnlitMaterial
        /// The camera island's lens bars and microphone: black glass, barely reflecting.
        let cameraBlack: PhysicallyBasedMaterial
        /// The lenses in the bars, a shade off black.
        let lens: PhysicallyBasedMaterial
        /// The flash: a warm white disc, lit a little so it reads white as on the photos.
        let flash: PhysicallyBasedMaterial

        init(coverArt: GlassArt, innerArt: GlassArt) async throws {
            var cameraBlack = PhysicallyBasedMaterial()
            cameraBlack.baseColor = .init(tint: FoldMaterialColor(srgbRed: 0.02, green: 0.02, blue: 0.02, alpha: 1))
            cameraBlack.metallic = 0.0
            cameraBlack.roughness = 0.3
            cameraBlack.specular = 0.15
            self.cameraBlack = cameraBlack
            var lens = PhysicallyBasedMaterial()
            lens.baseColor = .init(tint: FoldMaterialColor(srgbRed: 0.07, green: 0.07, blue: 0.08, alpha: 1))
            lens.metallic = 0.3
            lens.roughness = 0.1
            lens.clearcoat = 1.0
            self.lens = lens
            let flashColor = FoldMaterialColor(srgbRed: 0.96, green: 0.93, blue: 0.82, alpha: 1)
            var flash = PhysicallyBasedMaterial()
            flash.baseColor = .init(tint: flashColor)
            flash.metallic = 0.0
            flash.roughness = 0.35
            flash.emissiveColor = .init(color: flashColor)
            flash.emissiveIntensity = 0.6
            self.flash = flash
            coverGlass = try await Self.glass(coverArt, name: "android-fold-cover-art")
            innerGlass = try await Self.glass(innerArt, name: "android-fold-inner-art")
            var screen = UnlitMaterial(color: .black)
            screen.blending = .opaque
            self.screen = screen
            var backing = UnlitMaterial(color: .black)
            backing.blending = .opaque
            self.backing = backing
        }

        /// Glossy glass over the skin art; the display's hole is cut by alpha test.
        private static func glass(_ art: GlassArt, name: String) async throws -> PhysicallyBasedMaterial {
            let texture = try await TextureResource(image: art.color, withName: name, options: .init(semantic: .color))
            let opacity = try await TextureResource(image: art.opacity, withName: "\(name)-opacity", options: .init(semantic: .raw))
            var glass = PhysicallyBasedMaterial()
            glass.baseColor = .init(tint: .white, texture: .init(texture))
            glass.metallic = 0.0
            glass.roughness = 0.12
            glass.specular = 0.5
            glass.clearcoat = 1.0
            glass.clearcoatRoughness = 0.04
            glass.blending = .transparent(opacity: .init(scale: 1, texture: .init(opacity)))
            glass.opacityThreshold = 0.5
            return glass
        }
    }

    @MainActor
    struct Part {
        let name: String
        var builder: FoldMeshBuilder
        let material: any RealityKit.Material
        let joint: Joint
        /// The screen surface this part is, when it is one.
        var panel: FoldPanel?
        /// Whether the click mapping sees it.
        var mapsClicks = true
        /// Whether it is drawn; a part only the click mapping sees is not.
        var draws = true
        /// The body surface it is, when it takes the finish.
        var surface: Surface?
    }
}

// MARK: - Geometry

extension AndroidFoldModel {
    /// The model's measures in centimetres (the model space's unit), from the spec.
    @MainActor
    struct Geometry {
        let height: Float
        let innerScale: Float
        let coverScale: Float
        let hingeArtX: Float
        let leftWidth: Float
        let rightWidth: Float
        let thickness: Float
        let gap: Float
        let outerRadius: Float
        let hingeRadius: Float = 0.03
        let edgeRadius: Float = 0.07
        let frontRim: Float
        let backRim: Float
        let spineBand: Float
        /// The glass sits this far below the rim.
        let recess: Float = 0.03
        /// The display sits this far below the glass.
        let screenDrop: Float = 0.006
        /// Half the crease band's width: the display bends over this much on each side of the
        /// hinge line. The axis sits above the display (half the closed gap, the glass's recess and
        /// the display's drop), so a half's cut edge leaves the line as it folds; the band keeps
        /// the surface whole across it.
        let creaseHalfWidth: Float = 0.25
        /// Columns of the crease band: enough for its bend to read as a curve.
        let creaseColumns = 24
        /// How far the spine bulges past the hinge edge closed.
        let spineBulge: Float = 0.16
        /// The spine's chord sits this far below the hinge axis open, under the inner face.
        let spineTuck: Float = 0.1
        let spec: AndroidFoldModelSpec

        init(_ spec: AndroidFoldModelSpec) {
            self.spec = spec
            height = Float(spec.heightMillimetres / 10)
            innerScale = height / Float(spec.inner.artHeight)
            coverScale = height / Float(spec.cover.artHeight)
            hingeArtX = Float(spec.inner.screenX + spec.innerHingeX)
            leftWidth = hingeArtX * innerScale
            rightWidth = (Float(spec.inner.artWidth) - hingeArtX) * innerScale
            thickness = Float(spec.halfThicknessMillimetres / 10)
            gap = Float(spec.closedGapMillimetres / 10)
            outerRadius = Float(spec.outerCornerRadius) * innerScale
            frontRim = max(Float(spec.inner.rimWidth) * innerScale, edgeRadius + 0.01)
            backRim = max(Float(spec.cover.rimWidth) * coverScale, edgeRadius + 0.01)
            spineBand = Float(spec.spineWidth) * coverScale
        }

        /// The hinge axis: along z, at the gap's middle above the inner faces.
        var axisY: Float { thickness / 2 + gap / 2 }
        var top: Float { thickness / 2 }
        var bottom: Float { -thickness / 2 }

        func outline(_ joint: Joint) -> FoldOutline {
            switch joint {
            case .right:
                FoldOutline(
                    minX: 0, maxX: rightWidth, minZ: -height / 2, maxZ: height / 2,
                    radii: SIMD4(hingeRadius, outerRadius, outerRadius, hingeRadius), hinge: .minX
                )
            default:
                FoldOutline(
                    minX: -leftWidth, maxX: 0, minZ: -height / 2, maxZ: height / 2,
                    radii: SIMD4(outerRadius, hingeRadius, hingeRadius, outerRadius), hinge: .maxX
                )
            }
        }

        /// Skinning matrices for the joints at `hingeAngle`: the left half turns about the axis
        /// by the fold (up over the inner face), the spine by half of it, tucked under the inner
        /// face when open and flush with the hinge edges closed.
        func skin(hingeAngle: Double) -> [simd_float4x4] {
            let opening = Float(min(max(hingeAngle, 0), 180))
            let fold = -(180 - opening) * .pi / 180
            let toAxis = translation([0, axisY, 0])
            let fromAxis = translation([0, -axisY, 0])
            let left = toAxis * rotationZ(fold) * fromAxis
            let tuck = spineTuck * opening / 180
            let spine = toAxis * rotationZ(fold / 2) * translation([0, -tuck, 0]) * fromAxis
            return [matrix_identity_float4x4, left, spine]
        }

        // MARK: Halves

        func half(_ joint: Joint, materials: Materials, finish: FinishMaterials) -> [Part] {
            let outline = outline(joint)
            var parts: [Part] = []
            parts.append(Part(
                name: "\(joint)-shell", builder: shell(outline), material: finish.rim, joint: joint, surface: .rim
            ))

            // Front: the inner art's glass and this half of the inner display.
            let frontGlass = outline.inset(frontRim)
            var glass = FoldMeshBuilder()
            glass.cap(frontGlass.loop(y: top - recess), normal: [0, 1, 0]) { innerArtCoordinate($0) }
            parts.append(Part(name: "\(joint)-inner-glass", builder: glass, material: materials.innerGlass, joint: joint))
            // Black under the display, inside the rim: where the art's hole and the display's
            // edge part by a sample, the body never shows through.
            var backing = FoldMeshBuilder()
            backing.cap(frontGlass.loop(y: top - recess - 2 * screenDrop), normal: [0, 1, 0])
            parts.append(Part(name: "\(joint)-inner-backing", builder: backing, material: materials.backing, joint: joint, mapsClicks: false))
            // This half of the display stops where the crease band starts (`creaseBand`); the
            // click mapping keeps the half whole up to the hinge line.
            parts.append(Part(
                name: "\(joint)-inner-screen", builder: innerScreen(joint, cut: creaseHalfWidth), material: materials.screen,
                joint: joint, panel: .inner, mapsClicks: false
            ))
            parts.append(Part(
                name: "\(joint)-inner-screen-clicks", builder: innerScreen(joint), material: materials.screen,
                joint: joint, panel: .inner, draws: false
            ))

            // Back: the cover (left) or the frosted back (right).
            let backGlass = outline.inset(backRim, hinge: spineBand).loop(y: bottom + recess)
            var back = FoldMeshBuilder()
            if joint == .left {
                back.cap(backGlass, normal: [0, -1, 0]) { coverArtCoordinate($0) }
                var backing = FoldMeshBuilder()
                backing.cap(outline.inset(backRim, hinge: spineBand).loop(y: bottom + recess + 2 * screenDrop), normal: [0, -1, 0])
                parts.append(Part(name: "cover-backing", builder: backing, material: materials.backing, joint: joint, mapsClicks: false))
                parts.append(Part(name: "cover-glass", builder: back, material: materials.coverGlass, joint: joint))
                parts.append(Part(
                    name: "cover-screen", builder: coverScreen(), material: materials.screen, joint: joint, panel: .cover
                ))
            } else {
                back.cap(backGlass, normal: [0, -1, 0])
                parts.append(Part(name: "back-glass", builder: back, material: finish.back, joint: joint, surface: .back))
            }
            return parts
        }

        /// The half's sides as one aluminium shell: the wall from the recessed front glass up to
        /// the rim, a rounded edge, the flat side, a rounded edge, the back rim down to the
        /// recessed back glass. The hinge side stays a flat wall, glass to glass.
        private func shell(_ outline: FoldOutline) -> FoldMeshBuilder {
            var builder = FoldMeshBuilder()
            let steps = 6
            typealias Ring = [(position: SIMD3<Float>, normal: SIMD3<Float>)]
            func ring(outer: Float, hinge: Float, y: Float, horizontal: Float, vertical: Float) -> Ring {
                outline.inset(outer, hinge: hinge).points(y: y).map { point in
                    var position = point.position
                    var h = horizontal, v = vertical
                    if point.hingeShare > 0.999, hinge == 0 {
                        // The hinge side is a straight wall between the glasses.
                        position.y = min(max(position.y, bottom + recess), top - recess)
                        h = 1
                        v = 0
                    }
                    let flat = SIMD3<Float>(point.normal.x, 0, point.normal.y)
                    return (position, flat * h + SIMD3(0, v, 0))
                }
            }
            // Front glass wall (facing inward) and front rim.
            builder.band(
                ring(outer: frontRim, hinge: 0, y: top - recess, horizontal: -1, vertical: 0),
                ring(outer: frontRim, hinge: 0, y: top, horizontal: -1, vertical: 0)
            )
            builder.band(
                ring(outer: frontRim, hinge: 0, y: top, horizontal: 0, vertical: 1),
                ring(outer: edgeRadius, hinge: 0, y: top, horizontal: 0, vertical: 1)
            )
            // Front rounded edge.
            var previous = ring(outer: edgeRadius, hinge: 0, y: top, horizontal: 0, vertical: 1)
            for step in 1 ... steps {
                let angle = Float(step) / Float(steps) * .pi / 2
                let next = ring(
                    outer: edgeRadius * (1 - sin(angle)), hinge: 0,
                    y: top - edgeRadius * (1 - cos(angle)),
                    horizontal: sin(angle), vertical: cos(angle)
                )
                builder.band(previous, next)
                previous = next
            }
            // Side wall.
            let wallBottom = ring(outer: 0, hinge: 0, y: bottom + edgeRadius, horizontal: 1, vertical: 0)
            builder.band(previous, wallBottom)
            previous = wallBottom
            // Back rounded edge.
            for step in 1 ... steps {
                let angle = Float(step) / Float(steps) * .pi / 2
                let next = ring(
                    outer: edgeRadius * (1 - cos(angle)), hinge: 0,
                    y: bottom + edgeRadius * (1 - sin(angle)),
                    horizontal: cos(angle), vertical: -sin(angle)
                )
                builder.band(previous, next)
                previous = next
            }
            // Back rim (wider at the hinge: the spine band the cover art draws) and back glass wall.
            builder.band(
                ring(outer: edgeRadius, hinge: 0, y: bottom, horizontal: 0, vertical: -1),
                ring(outer: backRim, hinge: spineBand, y: bottom, horizontal: 0, vertical: -1)
            )
            builder.band(
                ring(outer: backRim, hinge: spineBand, y: bottom, horizontal: -1, vertical: 0),
                ring(outer: backRim, hinge: spineBand, y: bottom + recess, horizontal: -1, vertical: 0)
            )
            return builder
        }

        // MARK: Screens

        /// The inner display's extent in model space (x across, z down the face).
        private var innerScreenBounds: (left: Float, right: Float, top: Float, bottom: Float) {
            let face = spec.inner
            return (
                (Float(face.screenX) - hingeArtX) * innerScale,
                (Float(face.screenX + face.screenWidth) - hingeArtX) * innerScale,
                (Float(face.screenY) - Float(face.artHeight) / 2) * innerScale,
                (Float(face.screenY + face.screenHeight) - Float(face.artHeight) / 2) * innerScale
            )
        }

        private var innerScreenY: Float { top - recess - screenDrop }

        /// Texture coordinates over the whole inner display (v up), so one texture spans the
        /// halves and the crease. Half a display pixel in from each edge: filtering at the very
        /// edge would wrap to the opposite one.
        private func innerTextureCoordinate(_ point: SIMD3<Float>) -> SIMD2<Float> {
            let bounds = innerScreenBounds
            let half = Float(0.5) * innerScale
            return [
                (point.x - bounds.left + half) / (bounds.right - bounds.left + 2 * half),
                1 - (point.z - bounds.top + half) / (bounds.bottom - bounds.top + 2 * half),
            ]
        }

        /// This half of the inner display, from its outer edge to `cut` short of the hinge line.
        private func innerScreen(_ joint: Joint, cut: Float = 0) -> FoldMeshBuilder {
            let bounds = innerScreenBounds
            let radius = screenCornerRadius(spec.inner) * innerScale
            let outline = joint == .right
                ? FoldOutline(
                    minX: cut, maxX: bounds.right, minZ: bounds.top, maxZ: bounds.bottom,
                    radii: SIMD4(0, radius, radius, 0), hinge: .minX
                )
                : FoldOutline(
                    minX: bounds.left, maxX: -cut, minZ: bounds.top, maxZ: bounds.bottom,
                    radii: SIMD4(radius, 0, 0, radius), hinge: .maxX
                )
            var builder = FoldMeshBuilder()
            builder.cap(outline.loop(y: innerScreenY), normal: [0, 1, 0]) { innerTextureCoordinate($0) }
            return builder
        }

        /// The inner display across the hinge line, `creaseHalfWidth` on each side, flat at rest.
        struct CreaseBand {
            let rest: FoldMeshBuilder
            /// Per vertex, where it sits across the band: 0 on the left half's cut edge, 1 on the
            /// right half's.
            let across: [Float]
            let halfWidth: Float

            /// The band with the left half at `left` (its skinning matrix; the right half is
            /// still): a quadratic Bézier in the fold's cross-section from the left cut edge,
            /// through where the two halves' surfaces meet, to the right cut edge. It leaves each
            /// half along its surface and bends inside the fold, in front of both halves' backing.
            func posed(left: simd_float4x4) -> FoldMeshBuilder {
                var builder = FoldMeshBuilder()
                let along = simd_normalize(SIMD3(left.columns.0.x, left.columns.0.y, left.columns.0.z))
                var indices: [UInt32] = []
                for (vertex, position) in rest.positions.enumerated() {
                    let s = across[vertex]
                    // Both edges at this vertex's depth (z): the left one moves with its half.
                    let leftRest = SIMD4(-halfWidth, position.y, position.z, 1)
                    let moved = left * leftRest
                    let start = SIMD3(moved.x, moved.y, moved.z)
                    let end = SIMD3(halfWidth, position.y, position.z)
                    // Where the left surface, run on toward the hinge, meets the right one. Flat
                    // (open), or so nearly closed that they barely meet, the chord's middle.
                    var control = (start + end) / 2
                    if abs(along.y) > 1e-4 {
                        let reach = (end.y - start.y) / along.y
                        if reach > 0, reach < 4 * halfWidth { control = start + reach * along }
                    }
                    let a = (1 - s) * (1 - s), b = 2 * (1 - s) * s, c = s * s
                    let point = a * start + b * control + c * end
                    let tangent = 2 * (1 - s) * (control - start) + 2 * s * (end - control)
                    // Facing the viewer side, as the halves' faces do.
                    let up = (1 - s) * SIMD3(left.columns.1.x, left.columns.1.y, left.columns.1.z) + s * SIMD3(0, 1, 0)
                    var normal = simd_length(tangent) > 1e-6
                        ? simd_normalize(SIMD3(-tangent.y, tangent.x, 0))
                        : up
                    if simd_dot(normal, up) < 0 { normal = -normal }
                    indices.append(builder.vertex(point, normal: normal, uv: rest.textureCoordinates[vertex]))
                }
                builder.appendTriangles(rest.triangles.map { indices[Int($0)] })
                return builder
            }
        }

        func creaseBand() -> CreaseBand {
            let bounds = innerScreenBounds
            var builder = FoldMeshBuilder()
            var across: [Float] = []
            var columns: [(top: UInt32, bottom: UInt32)] = []
            for column in 0 ... creaseColumns {
                let s = Float(column) / Float(creaseColumns)
                let x = -creaseHalfWidth + 2 * creaseHalfWidth * s
                let top = SIMD3(x, innerScreenY, bounds.top)
                let bottom = SIMD3(x, innerScreenY, bounds.bottom)
                columns.append((
                    builder.vertex(top, normal: [0, 1, 0], uv: innerTextureCoordinate(top)),
                    builder.vertex(bottom, normal: [0, 1, 0], uv: innerTextureCoordinate(bottom))
                ))
                across += [s, s]
            }
            for column in 0 ..< creaseColumns {
                let a = columns[column], b = columns[column + 1]
                builder.triangle(a.top, b.top, b.bottom)
                builder.triangle(a.top, b.bottom, a.bottom)
            }
            return CreaseBand(rest: builder, across: across, halfWidth: creaseHalfWidth)
        }

        /// The display surface's corner: inside the art's hole corner (so the hole never shows
        /// the body) and inside the glass (so the display never pokes through the rim).
        private func screenCornerRadius(_ face: AndroidFoldModelSpec.Face) -> Float {
            Float(face.holeCornerRadius) * 0.8
        }

        /// The cover display on the left half's back. Closed, the hinge is on its left: in the
        /// open model the cover's u grows away from the hinge, toward −x.
        private func coverScreen() -> FoldMeshBuilder {
            let face = spec.cover
            let near = -Float(face.screenX) * coverScale
            let far = -Float(face.screenX + face.screenWidth) * coverScale
            let screenTop = (Float(face.screenY) - Float(face.artHeight) / 2) * coverScale
            let screenBottom = (Float(face.screenY + face.screenHeight) - Float(face.artHeight) / 2) * coverScale
            let radius = screenCornerRadius(face) * coverScale
            let outline = FoldOutline(
                minX: far, maxX: near, minZ: screenTop, maxZ: screenBottom,
                radii: SIMD4(repeating: radius), hinge: nil
            )
            var builder = FoldMeshBuilder()
            let half = Float(0.5) * coverScale
            builder.cap(outline.loop(y: bottom + recess + screenDrop), normal: [0, -1, 0]) { point in
                [
                    (near - point.x + half) / (near - far + 2 * half),
                    1 - (point.z - screenTop + half) / (screenBottom - screenTop + 2 * half),
                ]
            }
            return builder
        }

        func innerArtCoordinate(_ point: SIMD3<Float>) -> SIMD2<Float> {
            let face = spec.inner
            let artX = hingeArtX + point.x / innerScale
            let artY = point.z / innerScale + Float(face.artHeight) / 2
            return [artX / Float(face.artWidth), 1 - artY / Float(face.artHeight)]
        }

        func coverArtCoordinate(_ point: SIMD3<Float>) -> SIMD2<Float> {
            let face = spec.cover
            let artX = -point.x / coverScale
            let artY = point.z / coverScale + Float(face.artHeight) / 2
            return [artX / Float(face.artWidth), 1 - artY / Float(face.artHeight)]
        }

        // MARK: Spine and camera

        /// The hinge spine: a half-elliptic cylinder along the hinge with a flat chord, closed at
        /// both ends; it fills the hinge edge closed and hides under the halves open.
        func spinePart(material: any RealityKit.Material) -> Part {
            var builder = FoldMeshBuilder()
            let across = thickness + gap / 2
            let bulge = spineBulge
            let ends = (min: -height / 2 + 0.02, max: height / 2 - 0.02)
            let steps = 16
            // The section in x–y at rest (open): outward is −y.
            let section: [(point: SIMD2<Float>, normal: SIMD2<Float>)] = (0 ... steps).map { step in
                let angle = Float(step) / Float(steps) * .pi
                let point = SIMD2<Float>(across * cos(angle), axisY - bulge * sin(angle))
                let normal = simd_normalize(SIMD2<Float>(cos(angle) / across, -sin(angle) / bulge))
                return (point, normal)
            }
            func ring(_ z: Float) -> [(position: SIMD3<Float>, normal: SIMD3<Float>)] {
                section.map { (SIMD3($0.point.x, $0.point.y, z), SIMD3($0.normal.x, $0.normal.y, 0)) }
            }
            // The curved outside, as an open strip (not a loop).
            let near = ring(ends.min), far = ring(ends.max)
            let a = near.map { builder.vertex($0.position, normal: $0.normal) }
            let b = far.map { builder.vertex($0.position, normal: $0.normal) }
            for index in 0 ..< steps {
                builder.triangle(a[index], a[index + 1], b[index + 1])
                builder.triangle(a[index], b[index + 1], b[index])
            }
            // The chord, facing the inside of the fold.
            let chord = [
                builder.vertex([across, axisY, ends.min], normal: [0, 1, 0]),
                builder.vertex([-across, axisY, ends.min], normal: [0, 1, 0]),
                builder.vertex([-across, axisY, ends.max], normal: [0, 1, 0]),
                builder.vertex([across, axisY, ends.max], normal: [0, 1, 0]),
            ]
            builder.triangle(chord[0], chord[1], chord[2])
            builder.triangle(chord[0], chord[2], chord[3])
            // End caps.
            for (z, normal) in [(ends.min, Float(-1)), (ends.max, Float(1))] {
                builder.cap(section.map { SIMD3($0.point.x, $0.point.y, z) }, normal: [0, 0, normal])
            }
            return Part(name: "spine", builder: builder, material: material, joint: .spine, surface: .rim)
        }

        /// The rear camera island: a raised rounded block on the right half's back, at the spec's
        /// place, in the body's finish, with the lens bars, lenses, flash and microphone on its
        /// face (each a flat shape a hair proud of the face, drawn only).
        func cameraIsland(finish: FinishMaterials, materials: Materials) -> [Part] {
            let camera = spec.camera
            let outer = rightWidth - Float(camera.fromOuterEdge / 10)
            let topZ = -height / 2 + Float(camera.fromTop / 10)
            let face = bottom - Float(camera.protrusion / 10)
            var parts = [Part(
                name: "camera-island", builder: cameraBlock(outer: outer, topZ: topZ, face: face),
                material: finish.island, joint: .right, surface: .island
            )]
            func shapes(_ name: String, _ cutouts: [AndroidFoldModelSpec.CameraModule.Cutout], lift: Float, material: PhysicallyBasedMaterial) {
                var builder = FoldMeshBuilder()
                for cutout in cutouts {
                    let maxX = outer - Float(cutout.fromOuterEdge / 10)
                    let minZ = topZ + Float(cutout.fromTop / 10)
                    let outline = FoldOutline(
                        minX: maxX - Float(cutout.width / 10), maxX: maxX,
                        minZ: minZ, maxZ: minZ + Float(cutout.height / 10),
                        radii: SIMD4(repeating: Float(cutout.cornerRadius / 10)), hinge: nil
                    )
                    builder.cap(outline.loop(y: face - lift), normal: [0, -1, 0])
                }
                parts.append(Part(name: name, builder: builder, material: material, joint: .right, mapsClicks: false))
            }
            shapes("camera-lens-bars", camera.lensBars, lift: 0.004, material: materials.cameraBlack)
            shapes("camera-lenses", camera.lenses, lift: 0.008, material: materials.lens)
            shapes("camera-flash", [camera.flash], lift: 0.004, material: materials.flash)
            shapes("camera-microphone", [camera.microphone], lift: 0.004, material: materials.cameraBlack)
            return parts
        }

        private func cameraBlock(outer: Float, topZ: Float, face: Float) -> FoldMeshBuilder {
            let camera = spec.camera
            let radius = Float(camera.cornerRadius / 10)
            let outline = FoldOutline(
                minX: outer - Float(camera.width / 10), maxX: outer,
                minZ: topZ, maxZ: topZ + Float(camera.height / 10),
                radii: SIMD4(repeating: radius), hinge: nil
            )
            let base = bottom + 0.01
            let edge: Float = 0.05
            var builder = FoldMeshBuilder()
            typealias Ring = [(position: SIMD3<Float>, normal: SIMD3<Float>)]
            func ring(_ inset: Float, _ y: Float, _ h: Float, _ v: Float) -> Ring {
                outline.inset(inset).points(y: y).map { ($0.position, SIMD3($0.normal.x * h, v, $0.normal.y * h)) }
            }
            var previous = ring(0, base, 1, 0)
            let wall = ring(0, face + edge, 1, 0)
            builder.band(previous, wall)
            previous = wall
            for step in 1 ... 5 {
                let angle = Float(step) / 5 * .pi / 2
                let next = ring(edge * (1 - cos(angle)), face + edge * (1 - sin(angle)), cos(angle), -sin(angle))
                builder.band(previous, next)
                previous = next
            }
            builder.cap(outline.inset(edge).loop(y: face), normal: [0, -1, 0])
            return builder
        }

        private func translation(_ offset: SIMD3<Float>) -> simd_float4x4 {
            var matrix = matrix_identity_float4x4
            matrix.columns.3 = SIMD4(offset, 1)
            return matrix
        }

        private func rotationZ(_ angle: Float) -> simd_float4x4 {
            simd_float4x4(simd_quatf(angle: angle, axis: [0, 0, 1]))
        }
    }
}
