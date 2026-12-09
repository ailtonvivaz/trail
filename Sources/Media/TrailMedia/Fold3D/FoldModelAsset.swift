import Foundation
import TrailLogging
import RealityKit
import simd

public enum FoldModelAssetError: Error, Equatable, Sendable {
    case modelNotFound
    case foldClipNotFound
    case screenNotFound(FoldPanel)
    case skeletonNotFound
    case foldClipUnreadable
}

/// The iPhone Duo model Xcode ships for Device Hub, read in place from the active Xcode (never
/// copied or bundled). Everything the mirror needs is taken from the asset itself: the fold clip,
/// the skeleton for CPU skinning, the two screen surfaces and the clip's measured hinge angles.
@MainActor
public final class FoldModelAsset: FoldModel {
    /// Asset identifiers inside `V68.usdz`.
    public enum Identifier {
        public static let foldClip = "l_over_r"
        public static let innerScreenMaterial = "CvyXbAGXoolRUYl"
        public static let coverScreenMaterial = "YqugYDOqMSOpqyA"
        /// Each button's press, as Device Hub plays it.
        public static let buttonClips: [FoldButton: String] = [
            .volumeUp: "volumeup_button",
            .volumeDown: "volumedown_button",
            .power: "power_button",
            .cameraControl: "photo_button",
        ]
    }

    public let device = FoldDeviceModel.iPhoneDuo
    public private(set) var shell: FoldShellColor
    private var finishMaterials: [FoldShellColor: [String: any RealityKit.Material]] = [:]
    public let root: Entity
    public let model: ModelEntity
    /// The model file it was read from (in place, inside Xcode).
    public let url: URL
    public let timeline: FoldHingeTimeline
    public let screenMaterialIndices: [FoldPanel: Int]
    public let screens: [FoldPanel: FoldSkinnedMesh]
    /// Every triangle of the device, for occlusion of a click.
    public let body: FoldSkinnedMesh
    public let buttons: [FoldButtonRig]
    /// How far each button is pushed in (`setButtonPush`).
    private var buttonPush: [FoldButton: Float] = [:]

    private let frames: [[Transform]]
    private let firstFrame: Int
    private let frameInterval: Double
    private let jointParents: [Int?]
    private let inverseBindPoses: [simd_float4x4]

    public static func load(from url: URL, shell: FoldShellColor) async throws -> FoldModelAsset {
        let root = try await Entity(contentsOf: try shell.layer(over: url))
        return try FoldModelAsset(root: root, url: url, shell: shell)
    }

    /// The device's own materials in the `shell` color, by name (the screens' are left out: the
    /// renderer replaces them). Loaded once per color when the appearance changes.
    public static func shellMaterials(from url: URL, shell: FoldShellColor) async throws -> [String: any RealityKit.Material] {
        let root = try await Entity(contentsOf: try shell.layer(over: url))
        var materials: [String: any RealityKit.Material] = [:]
        func collect(_ entity: Entity) {
            for material in entity.components[ModelComponent.self]?.materials ?? [] {
                if let name = FoldShellColor.name(of: material) { materials[name] = material }
            }
            entity.children.forEach(collect)
        }
        collect(root)
        materials[Identifier.innerScreenMaterial] = nil
        materials[Identifier.coverScreenMaterial] = nil
        return materials
    }

    private init(root: Entity, url: URL, shell: FoldShellColor) throws {
        self.shell = shell
        root.stopAllAnimations()
        guard let model = Self.screenModel(in: root),
              let component = model.components[ModelComponent.self]
        else { throw FoldModelAssetError.modelNotFound }
        let materialIndices = try Self.screenMaterialIndices(component.materials)
        guard let skeleton = component.mesh.contents.skeletons.first,
              skeleton.joints.count == model.jointNames.count
        else { throw FoldModelAssetError.skeletonNotFound }

        guard let (clip, trim) = Self.clip(named: Identifier.foldClip, in: root) else {
            throw FoldModelAssetError.foldClipNotFound
        }
        guard clip.jointNames == model.jointNames, !clip.frames.isEmpty else {
            throw FoldModelAssetError.foldClipUnreadable
        }
        let interval = Double(clip.frameInterval)
        let first = Int(((trim.start - clip.start) / interval).rounded())
        let last = min(Int(((trim.end - clip.start) / interval).rounded()), clip.frames.count - 1)
        guard interval > 0, first >= 0, last > first else {
            throw FoldModelAssetError.foldClipUnreadable
        }

        var screens: [FoldPanel: FoldSkinnedMesh] = [:]
        var bodyParts: [FoldSkinnedMesh] = []
        for part in component.mesh.contents.models.flatMap(\.parts) {
            guard let mesh = Self.skinnedMesh(part) else { continue }
            bodyParts.append(mesh)
            for (panel, index) in materialIndices where part.materialIndex == index {
                screens[panel] = mesh
            }
        }
        for panel in [FoldPanel.inner, .cover] where screens[panel] == nil {
            throw FoldModelAssetError.screenNotFound(panel)
        }
        guard let body = FoldSkinnedMesh.merged(bodyParts) else {
            throw FoldModelAssetError.modelNotFound
        }

        self.root = root
        self.model = model
        self.url = url
        self.screenMaterialIndices = materialIndices
        self.screens = screens
        self.body = body
        self.frames = clip.frames[first ... last].map { Array($0) }
        self.firstFrame = first
        self.frameInterval = interval
        self.jointParents = skeleton.joints.map(\.parentIndex)
        self.inverseBindPoses = skeleton.joints.map(\.inverseBindPoseMatrix)
        self.buttons = Self.buttonRigs(
            in: root,
            jointNames: model.jointNames,
            body: body,
            parents: skeleton.joints.map(\.parentIndex),
            inverseBindPoses: skeleton.joints.map(\.inverseBindPoseMatrix)
        )

        guard let cover = screens[.cover] else { throw FoldModelAssetError.screenNotFound(.cover) }
        let angles = Self.measuredHingeAngles(
            cover: cover,
            frames: frames,
            parents: jointParents,
            inverseBindPoses: inverseBindPoses
        )
        guard let timeline = FoldHingeTimeline(sampleInterval: interval, angles: angles) else {
            throw FoldModelAssetError.foldClipUnreadable
        }
        self.timeline = timeline
        MediaLog.render.info(
            "Fold model ready samples=\(timeline.angles.count, privacy: .public) clipSeconds=\(timeline.duration, privacy: .public) midAngle=\(timeline.hingeAngle(atClipTime: timeline.duration / 2), privacy: .public)"
        )
    }

    // MARK: FoldModel

    public var meshSpace: Entity { model }

    public func pose(hingeAngle: Double) -> [simd_float4x4] {
        var joints = jointTransforms(forHingeAngle: hingeAngle)
        for rig in buttons {
            guard let push = buttonPush[rig.button], push != 0, rig.joint < joints.count else { continue }
            joints[rig.joint].translation += simd_normalize(rig.pressTranslation) * push
        }
        model.jointTransforms = joints
        return skinMatrices(for: joints)
    }

    public func setButtonPush(_ push: [FoldButton: Float]) {
        buttonPush = push
    }

    public func setScreenMaterial(_ material: any RealityKit.Material, for panel: FoldPanel) {
        guard let index = screenMaterialIndices[panel],
              var component = model.components[ModelComponent.self]
        else { return }
        component.materials[index] = material
        model.components.set(component)
    }

    /// Puts Apple's materials of the `shell` finish in place, by name; the screens keep theirs.
    /// Each finish's materials load once.
    public func applyFinish(_ shell: FoldShellColor) async throws {
        guard shell != self.shell else { return }
        let materials: [String: any RealityKit.Material]
        if let cached = finishMaterials[shell] {
            materials = cached
        } else {
            materials = try await Self.shellMaterials(from: url, shell: shell)
            finishMaterials[shell] = materials
        }
        func apply(_ entity: Entity) {
            if var component = entity.components[ModelComponent.self] {
                var changed = false
                for index in component.materials.indices {
                    guard let name = FoldShellColor.name(of: component.materials[index]),
                          let replacement = materials[name]
                    else { continue }
                    component.materials[index] = replacement
                    changed = true
                }
                if changed { entity.components.set(component) }
            }
            entity.children.forEach(apply)
        }
        apply(root)
        self.shell = shell
    }

    /// The skeleton pose that shows `hingeAngle`.
    public func jointTransforms(forHingeAngle hingeAngle: Double) -> [Transform] {
        jointTransforms(atClipTime: timeline.clipTime(forHingeAngle: hingeAngle))
    }

    public func jointTransforms(atClipTime time: Double) -> [Transform] {
        let position = min(max(time / frameInterval, 0), Double(frames.count - 1))
        let lower = Int(position.rounded(.down))
        let upper = min(lower + 1, frames.count - 1)
        let fraction = Float(position - Double(lower))
        guard fraction > 0 else { return frames[lower] }
        return zip(frames[lower], frames[upper]).map { start, end in
            Transform(
                scale: simd_mix(start.scale, end.scale, SIMD3(repeating: fraction)),
                rotation: simd_slerp(start.rotation, end.rotation, fraction),
                translation: simd_mix(start.translation, end.translation, SIMD3(repeating: fraction))
            )
        }
    }

    /// Per-joint skinning matrices (joint model transform × inverse bind pose) for a pose.
    public func skinMatrices(for joints: [Transform]) -> [simd_float4x4] {
        Self.skinMatrices(joints: joints, parents: jointParents, inverseBindPoses: inverseBindPoses)
    }

    private static func skinMatrices(
        joints: [Transform],
        parents: [Int?],
        inverseBindPoses: [simd_float4x4]
    ) -> [simd_float4x4] {
        var modelSpace = [simd_float4x4](repeating: matrix_identity_float4x4, count: joints.count)
        for index in joints.indices {
            let local = joints[index].matrix
            if let parent = parents[index], parent < index {
                modelSpace[index] = modelSpace[parent] * local
            } else {
                modelSpace[index] = local
            }
        }
        return modelSpace.indices.map { modelSpace[$0] * inverseBindPoses[$0] }
    }

    /// The opening at each clip sample: the cover rides the folding half, so its normal turns
    /// by the fold; 180° minus that turn from the first (flat) sample is the hinge angle.
    private static func measuredHingeAngles(
        cover: FoldSkinnedMesh,
        frames: [[Transform]],
        parents: [Int?],
        inverseBindPoses: [simd_float4x4]
    ) -> [Double] {
        guard let coordinates = cover.textureCoordinates,
              let minU = coordinates.indices.min(by: { coordinates[$0].x < coordinates[$1].x }),
              let maxU = coordinates.indices.max(by: { coordinates[$0].x < coordinates[$1].x }),
              let minV = coordinates.indices.min(by: { coordinates[$0].y < coordinates[$1].y }),
              let maxV = coordinates.indices.max(by: { coordinates[$0].y < coordinates[$1].y })
        else { return [] }
        let normals = frames.map { joints -> SIMD3<Float> in
            let skinned = cover.skinned(with: skinMatrices(
                joints: joints,
                parents: parents,
                inverseBindPoses: inverseBindPoses
            ))
            return simd_normalize(simd_cross(
                skinned[maxU] - skinned[minU],
                skinned[maxV] - skinned[minV]
            ))
        }
        guard let reference = normals.first else { return [] }
        return normals.map { normal in
            let cosine = Double(min(max(simd_dot(normal, reference), -1), 1))
            return 180 - acos(cosine) * 180 / .pi
        }
    }

    private static func screenModel(in root: Entity) -> ModelEntity? {
        if let model = root as? ModelEntity,
           let materials = model.components[ModelComponent.self]?.materials,
           (try? screenMaterialIndices(materials)) != nil {
            return model
        }
        for child in root.children {
            if let found = screenModel(in: child) { return found }
        }
        return nil
    }

    private static func screenMaterialIndices(
        _ materials: [any RealityKit.Material]
    ) throws -> [FoldPanel: Int] {
        // Material order is not stable between loads; names are.
        func index(_ name: String) -> Int? {
            materials.firstIndex { material in
                (material as? ShaderGraphMaterial)?.name == name
                    || (material as? PhysicallyBasedMaterial)?.name == name
            }
        }
        guard let inner = index(Identifier.innerScreenMaterial) else {
            throw FoldModelAssetError.screenNotFound(.inner)
        }
        guard let cover = index(Identifier.coverScreenMaterial) else {
            throw FoldModelAssetError.screenNotFound(.cover)
        }
        return [.inner: inner, .cover: cover]
    }

    /// Each button's press clip, its joint and its vertices. A clip that is missing or moves no
    /// joint leaves its button out: the 3D mirror then offers it only from the menus.
    private static func buttonRigs(
        in root: Entity,
        jointNames: [String],
        body: FoldSkinnedMesh,
        parents: [Int?],
        inverseBindPoses: [simd_float4x4]
    ) -> [FoldButtonRig] {
        var clips: [FoldButton: [[Transform]]] = [:]
        for (button, name) in Identifier.buttonClips {
            guard let (clip, trim) = Self.clip(named: name, in: root), clip.jointNames == jointNames else {
                MediaLog.render.debug("Fold model has no press clip button=\(button, privacy: .public)")
                continue
            }
            let interval = Double(clip.frameInterval)
            guard interval > 0 else { continue }
            let first = max(Int(((trim.start - clip.start) / interval).rounded()), 0)
            let last = min(Int(((trim.end - clip.start) / interval).rounded()), clip.frames.count - 1)
            guard last > first else { continue }
            clips[button] = clip.frames[first ... last].map { Array($0) }
        }
        let rigs = FoldButtonRig.rigs(
            clips: clips,
            body: body,
            skinMatrices: { skinMatrices(joints: $0, parents: parents, inverseBindPoses: inverseBindPoses) },
            clusterReach: 3
        )
        for rig in rigs {
            MediaLog.render.info(
                "Fold button rig button=\(rig.button, privacy: .public) joint=\(jointNames[rig.joint], privacy: .private) vertices=\(rig.vertices.count, privacy: .public) press=\(simd_length(rig.pressTranslation), privacy: .public) outward=\(rig.outward.x, privacy: .public),\(rig.outward.y, privacy: .public),\(rig.outward.z, privacy: .public) cluster=\(rig.cluster, privacy: .public)"
            )
        }
        return rigs
    }

    /// A finite clip of the asset (it also carries looping copies) unwrapped to its sampled joint
    /// animation and its trim window on that animation's timeline.
    private static func clip(
        named name: String,
        in root: Entity
    ) -> (SampledAnimation<JointTransforms>, (start: Double, end: Double))? {
        var owners: [Entity] = [root]
        while let entity = owners.popLast() {
            for animation in entity.availableAnimations
            where animation.name == name && animation.definition.duration.isFinite {
                // The first clip starts the timeline and the last runs to its end, so either
                // trim can be missing: its duration says where it ends.
                if let view = animation.definition as? AnimationView,
                   let source = view.source,
                   let sampled = sampledJoints(in: source) {
                    let start = view.trimStart ?? 0
                    return (sampled, (start, view.trimEnd ?? start + view.duration))
                }
            }
            owners.append(contentsOf: entity.children)
        }
        return nil
    }

    private static func sampledJoints(in definition: any AnimationDefinition) -> SampledAnimation<JointTransforms>? {
        if let sampled = definition as? SampledAnimation<JointTransforms> { return sampled }
        if let view = definition as? AnimationView, let source = view.source {
            return sampledJoints(in: source)
        }
        if let group = definition as? AnimationGroup {
            for member in group.group {
                if let sampled = sampledJoints(in: member) { return sampled }
            }
        }
        return nil
    }

    private static func skinnedMesh(_ part: MeshResource.Part) -> FoldSkinnedMesh? {
        let positions = part.positions.elements
        guard let influences = part.jointInfluences?.influences.elements,
              let triangles = part.triangleIndices?.elements,
              !positions.isEmpty
        else { return nil }
        return FoldSkinnedMesh(
            positions: positions,
            jointIndices: influences.map(\.jointIndex),
            jointWeights: influences.map(\.weight),
            triangles: triangles,
            textureCoordinates: part.textureCoordinates?.elements
        )
    }
}
