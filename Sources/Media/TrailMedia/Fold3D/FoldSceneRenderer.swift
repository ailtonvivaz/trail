import CoreGraphics
import CoreVideo
import Foundation
import Metal
import TrailLogging
import QuartzCore
import RealityKit
import simd

public enum FoldSceneRendererError: Error, Equatable, Sendable {
    case metalUnavailable
}

/// Offscreen RealityKit renderer for the fold mirror: the model posed from a hinge angle, the
/// lit panel's live frames on its screen, drawn into the mirror's Metal layer. The camera never
/// rotates (see `FoldCamera`), which keeps projection and click mapping exact. The scene, light
/// and camera are the same for every `FoldModel`.
@MainActor
public final class FoldSceneRenderer {
    public let model: any FoldModel

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let renderer: RealityRenderer
    private let pivot = Entity()
    private let cameraEntity = Entity()
    private let textureWriter: FoldScreenTextureWriter
    private let renderEvent: MTLSharedEvent
    private var renderEventValue: UInt64 = 0
    private var surfaces: [FoldPanel: LowLevelTexture] = [:]
    private var poseAngle: Double?
    private var screenPositions: [FoldPanel: [SIMD3<Float>]] = [:]
    private var bodyPositions: [SIMD3<Float>]?
    /// Hit indexes for the pose last applied, built on the first click after a pose change.
    private var screenIndexes: [FoldPanel: FoldSkinnedMesh.HitIndex] = [:]
    /// Texture points' places on each screen mesh (`outlineScenePoints`): pose-independent, kept.
    private var textureAnchors: [FoldPanel: [SIMD2<Float>: FoldSkinnedMesh.TextureAnchor?]] = [:]
    private var bodyIndex: FoldSkinnedMesh.HitIndex?
    private var skin: [simd_float4x4] = []

    /// The iPhone Duo's renderer.
    public convenience init(asset: FoldModelAsset) async throws {
        try await self.init(model: asset)
    }

    public init(model: any FoldModel) async throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let renderEvent = device.makeSharedEvent()
        else { throw FoldSceneRendererError.metalUnavailable }
        self.model = model
        self.device = device
        self.queue = queue
        self.renderEvent = renderEvent
        textureWriter = try FoldScreenTextureWriter(device: device)
        renderer = try RealityRenderer()
        renderer.cameraSettings.colorBackground = .color(CGColor(gray: 0, alpha: 0))
        renderer.cameraSettings.antialiasing = .multisample4X
        // Screens are unlit and must match the 2D mirror's pixels; tone mapping would shift them.
        renderer.cameraSettings.isToneMappingEnabled = false
        renderer.lighting.resource = try await EnvironmentResource(
            equirectangular: Self.studioEnvironment(),
            withName: nil
        )
        renderer.lighting.intensityExponent = 0.6

        pivot.addChild(model.root)
        renderer.entities.append(pivot)
        cameraEntity.components.set(PerspectiveCameraComponent(
            near: 0.005,
            far: 10,
            fieldOfViewInDegrees: FoldCamera.verticalFieldOfViewDegrees,
            fieldOfViewOrientation: .vertical
        ))
        renderer.entities.append(cameraEntity)
        renderer.activeCamera = cameraEntity

        for panel in [FoldPanel.inner, .cover] {
            var black = UnlitMaterial(color: .black)
            black.blending = .opaque
            model.setScreenMaterial(black, for: panel)
        }
    }

    // MARK: Shell


    /// What is behind the device: clear for the mirror, a color for an export.
    public func setBackground(_ color: CGColor) {
        renderer.cameraSettings.colorBackground = .color(color)
    }

    // MARK: Pose

    public func apply(_ pose: FoldPose) {
        if poseAngle != pose.hingeAngle {
            poseAngle = pose.hingeAngle
            skin = model.pose(hingeAngle: pose.hingeAngle)
            screenPositions = [:]
            bodyPositions = nil
            screenIndexes = [:]
            bodyIndex = nil
        }
        pivot.orientation = FoldPresentation.modelRotation(pose)
        pivot.position = .zero
    }

    /// Pushes the buttons in or slides them out (`FoldModel.setButtonPush`); the next `apply`
    /// poses them even when the hinge has not moved.
    public func setButtonPush(_ push: [FoldButton: Float]) {
        model.setButtonPush(push)
        poseAngle = nil
    }

    /// Each button as the pose last applied put it, in scene space.
    public func buttonPlacements() -> [FoldButtonPlacement] {
        let transform = modelToScene
        return model.buttons.compactMap { rig in
            guard rig.joint < skin.count else { return nil }
            let matrix = transform * skin[rig.joint]
            let points = rig.vertices.map { (matrix * SIMD4($0, 1)).xyz }
            guard !points.isEmpty else { return nil }
            let outward = (matrix * SIMD4(rig.outward, 0)).xyz
            guard simd_length(outward) > 0 else { return nil }
            return FoldButtonPlacement(
                button: rig.button,
                cluster: rig.cluster,
                points: points,
                center: points.reduce(.zero, +) / Float(points.count),
                outward: simd_normalize(outward)
            )
        }
    }

    /// Whether nothing of the device stands between `eye` and `point` (scene space), but for the
    /// last `margin` model units before it: the surface `point` sits under.
    public func isUnobstructed(_ point: SIMD3<Float>, from eye: SIMD3<Float>, margin: Float) -> Bool {
        let sceneToModel = modelToScene.inverse
        let origin = sceneToModel.transformPoint(eye)
        let target = sceneToModel.transformPoint(point)
        let length = simd_distance(origin, target)
        guard length > margin else { return true }
        if bodyPositions == nil { bodyPositions = model.body.skinned(with: skin) }
        guard let bodyPositions else { return true }
        let index = bodyIndex ?? model.body.hitIndex(skinnedPositions: bodyPositions)
        bodyIndex = index
        return model.body.nearestHit(
            origin: origin,
            direction: (target - origin) / length,
            skinnedPositions: bodyPositions,
            index: index,
            closerThan: length - margin,
            firstOnly: true
        ) == nil
    }

    /// Sacudir: moves the posed model as a hand shaking it would, on top of `apply`, after the
    /// camera framed the still pose (so the camera never chases the shake).
    public func applyShake(_ shake: FoldShake.Offset) {
        let roll = simd_quatf(angle: shake.roll * .pi / 180, axis: [0, 0, 1])
        let yaw = simd_quatf(angle: shake.yaw * .pi / 180, axis: [0, 1, 0])
        pivot.orientation = roll * yaw * pivot.orientation
        pivot.position = [shake.x, 0, 0]
    }

    // MARK: Screens

    /// Writes an upright frame of the lit panel onto that panel's screen; one turned half way
    /// (`pictureIsHalfTurned`) is turned back as it is written.
    public func show(
        _ pixelBuffer: CVPixelBuffer,
        on panel: FoldPanel,
        rotation: ScreenContentRotation,
        pictureIsHalfTurned: Bool = false,
        highlights: [FoldScreenHighlight] = [],
        touches: [TouchTrailMoment] = [],
        touchColor: CGColor? = nil,
        visualEffect: ScreenVisionEffect = .none
    ) {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let size = rotation.swapsAxes ? (height, width) : (width, height)
        guard let surface = surface(for: panel, width: size.0, height: size.1),
              let commandBuffer = queue.makeCommandBuffer()
        else { return }
        let target = surface.replace(using: commandBuffer)
        do {
            let retained = try textureWriter.encode(
                pixelBuffer,
                rotation: rotation,
                pictureIsHalfTurned: pictureIsHalfTurned,
                highlights: highlights,
                touches: touches,
                touchColor: touchColor,
                visualEffect: visualEffect,
                into: target,
                commandBuffer: commandBuffer
            )
            commandBuffer.addCompletedHandler { _ in _ = retained }
        } catch {
            MediaLog.render.debug(
                "Fold screen frame dropped panel=\(panel, privacy: .private) error=\(error: error)"
            )
        }
        commandBuffer.commit()
    }

    /// The panel that is not lit shows black.
    public func blank(_ panel: FoldPanel) {
        guard let surface = surfaces[panel], let commandBuffer = queue.makeCommandBuffer() else { return }
        textureWriter.encodeClear(surface.replace(using: commandBuffer), commandBuffer: commandBuffer)
        commandBuffer.commit()
    }

    private func surface(for panel: FoldPanel, width: Int, height: Int) -> LowLevelTexture? {
        if let existing = surfaces[panel],
           existing.descriptor.width == width, existing.descriptor.height == height {
            return existing
        }
        do {
            let texture = try LowLevelTexture(descriptor: .init(
                pixelFormat: .bgra8Unorm_srgb,
                width: width,
                height: height,
                textureUsage: [.shaderRead, .shaderWrite, .renderTarget]
            ))
            var material = UnlitMaterial()
            material.color = .init(texture: .init(try TextureResource(from: texture)))
            material.blending = .opaque
            model.setScreenMaterial(material, for: panel)
            surfaces[panel] = texture
            MediaLog.render.info(
                "Fold screen surface ready panel=\(panel, privacy: .private) size=\(width, privacy: .public)x\(height, privacy: .public)"
            )
            return texture
        } catch {
            MediaLog.render.error(
                "Fold screen surface failed panel=\(panel, privacy: .private) error=\(error: error)"
            )
            return nil
        }
    }

    // MARK: Rendering

    public var pixelFormat: MTLPixelFormat { .bgra8Unorm_srgb }
    public var metalDevice: MTLDevice { device }

    /// Renders into `drawable` and presents it once the GPU finishes the frame. `inTransaction`:
    /// the layer presents with the Core Animation transaction (`presentsWithTransaction`), so the
    /// frame lands together with the view that shows it.
    public func render(camera: FoldCamera, into drawable: CAMetalDrawable, inTransaction: Bool = false) throws {
        let value = try encode(camera: camera, into: drawable.texture)
        guard let commandBuffer = queue.makeCommandBuffer() else { return }
        commandBuffer.encodeWaitForEvent(renderEvent, value: value)
        if inTransaction {
            commandBuffer.commit()
            commandBuffer.waitUntilScheduled()
            drawable.present()
        } else {
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
    }

    /// Renders into an offscreen texture and returns when the GPU has finished.
    public func render(camera: FoldCamera, into texture: MTLTexture) async throws {
        let value = try encode(camera: camera, into: texture)
        guard let commandBuffer = queue.makeCommandBuffer() else { return }
        commandBuffer.encodeWaitForEvent(renderEvent, value: value)
        commandBuffer.commit()
        await commandBuffer.completed()
    }

    /// The scene as a still image `side`×`side` pixels square, transparent around the device and
    /// cropped to it (with `padding` pixels kept on each side); nil when nothing was drawn.
    public func image(side: Int, padding: Int) async throws -> CGImage? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: side,
            height: side,
            mipmapped: false
        )
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor),
              let camera = FoldCamera.fitting(
                  points: deviceOutline(),
                  viewSize: CGSize(width: side, height: side),
                  // The outline is the screens only; the body and its near edge in perspective
                  // reach past them, and the crop below trims the room left over.
                  margin: 0.12
              )
        else { return nil }
        try await render(camera: camera, into: texture)

        let bytesPerRow = side * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * side)
        texture.getBytes(
            &pixels,
            bytesPerRow: bytesPerRow,
            from: MTLRegionMake2D(0, 0, side, side),
            mipmapLevel: 0
        )
        // The device's bounds: any pixel with coverage (BGRA, alpha last).
        var minX = side, minY = side, maxX = -1, maxY = -1
        for y in 0 ..< side {
            let row = y * bytesPerRow
            for x in 0 ..< side where pixels[row + x * 4 + 3] > 0 {
                minX = min(minX, x)
                maxX = max(maxX, x)
                minY = min(minY, y)
                maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let full = CGImage(
                  width: side,
                  height: side,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: bytesPerRow,
                  space: space,
                  bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              )
        else { return nil }
        let crop = CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
            .insetBy(dx: -CGFloat(padding), dy: -CGFloat(padding))
            .intersection(CGRect(x: 0, y: 0, width: side, height: side))
        return full.cropping(to: crop)
    }

    private func encode(camera: FoldCamera, into texture: MTLTexture) throws -> UInt64 {
        cameraEntity.position = camera.position
        cameraEntity.orientation = simd_quatf(angle: 0, axis: [0, 1, 0])
        let output = try RealityRenderer.CameraOutput(.singleProjection(colorTexture: texture))
        renderEventValue += 1
        let value = renderEventValue
        try renderer.updateAndRender(
            deltaTime: 0,
            cameraOutput: output,
            actionsAfterRender: [.signal(renderEvent, value: value)]
        )
        return value
    }

    // MARK: Scene geometry

    private var modelToScene: simd_float4x4 {
        model.meshSpace.transformMatrix(relativeTo: nil)
    }

    private func skinnedScreen(_ panel: FoldPanel) -> [SIMD3<Float>] {
        if let cached = screenPositions[panel] { return cached }
        let positions = model.screens[panel]?.skinned(with: skin) ?? []
        screenPositions[panel] = positions
        return positions
    }

    /// The whole device body in scene space, for the pose last applied (costly: every vertex).
    public func bodyOutline() -> [SIMD3<Float>] {
        if bodyPositions == nil { bodyPositions = model.body.skinned(with: skin) }
        let transform = modelToScene
        return (bodyPositions ?? []).map { transform.transformPoint($0) }
    }

    /// Both screens in scene space: they span the whole device, which frames it.
    public func deviceOutline() -> [SIMD3<Float>] {
        let transform = modelToScene
        return [FoldPanel.inner, .cover].flatMap { panel in
            skinnedScreen(panel).map { transform.transformPoint($0) }
        }
    }

    /// The scene points showing texture points (normalized, top-left origin) of the panel, cheaply
    /// enough to run per touch: each point's place on the mesh is found once and kept, so a new
    /// pose costs one weighted sum per point. No occlusion test: an outline, not a hit.
    public func outlineScenePoints(forTexturePoints points: [CGPoint], panel: FoldPanel) -> [SIMD3<Float>] {
        guard let mesh = model.screens[panel] else { return [] }
        let positions = skinnedScreen(panel)
        let transform = modelToScene
        var anchors = textureAnchors[panel] ?? [:]
        defer { textureAnchors[panel] = anchors }
        return points.compactMap { point in
            let key = SIMD2(Float(point.x), Float(1 - point.y))
            let anchor: FoldSkinnedMesh.TextureAnchor?
            if let kept = anchors[key] {
                anchor = kept
            } else {
                anchor = mesh.anchor(atTextureCoordinate: key)
                anchors[key] = .some(anchor)
            }
            guard let anchor, let position = mesh.position(of: anchor, skinnedPositions: positions) else { return nil }
            return transform.transformPoint(position)
        }
    }

    /// The scene point showing a texture point (normalized, top-left origin) of the panel.
    public func scenePoint(forTexturePoint point: CGPoint, panel: FoldPanel) -> SIMD3<Float>? {
        guard let mesh = model.screens[panel],
              let position = mesh.position(
                  atTextureCoordinate: SIMD2(Float(point.x), Float(1 - point.y)),
                  skinnedPositions: skinnedScreen(panel)
              )
        else { return nil }
        return modelToScene.transformPoint(position)
    }

    /// The lit panel's texture point (normalized, top-left origin) under a view point, when the
    /// nearest surface along the ray is that panel's screen.
    public func texturePoint(
        at viewPoint: CGPoint,
        camera: FoldCamera,
        viewSize: CGSize,
        panel: FoldPanel
    ) -> CGPoint? {
        guard let screen = model.screens[panel] else { return nil }
        let (origin, direction) = camera.ray(through: viewPoint, viewSize: viewSize)
        let sceneToModel = modelToScene.inverse
        let modelOrigin = sceneToModel.transformPoint(origin)
        let modelDirection = simd_normalize(sceneToModel.transformVector(direction))

        // The skinned screen, and a surface the model posed itself (the Pixel's crease band,
        // over the line where the halves part once folded): the nearer hit shows the pixel.
        var candidates: [(FoldSkinnedMesh.Hit, SIMD2<Float>)] = []
        let screenPositions = skinnedScreen(panel)
        let screenIndex = screenIndexes[panel] ?? screen.hitIndex(skinnedPositions: screenPositions)
        screenIndexes[panel] = screenIndex
        if let hit = screen.nearestHit(origin: modelOrigin, direction: modelDirection,
                                       skinnedPositions: screenPositions, index: screenIndex),
           let uv = screen.textureCoordinate(at: hit) {
            candidates.append((hit, uv))
        }
        if let posed = model.posedScreen(panel),
           let hit = posed.nearestHit(origin: modelOrigin, direction: modelDirection, skinnedPositions: posed.positions),
           let uv = posed.textureCoordinate(at: hit) {
            candidates.append((hit, uv))
        }
        guard let (screenHit, coordinate) = candidates.min(by: { $0.0.distance < $1.0.distance }) else { return nil }

        // Occlusion: anything of the device nearer than the screen (the other half, the frame)
        // takes the click. The screen glass itself is part of the body, so allow a hair.
        if bodyPositions == nil { bodyPositions = model.body.skinned(with: skin) }
        if let bodyPositions {
            let index = bodyIndex ?? model.body.hitIndex(skinnedPositions: bodyPositions)
            bodyIndex = index
            if model.body.nearestHit(
                origin: modelOrigin,
                direction: modelDirection,
                skinnedPositions: bodyPositions,
                index: index,
                closerThan: screenHit.distance - 0.05,
                firstOnly: true
            ) != nil {
                return nil
            }
        }
        return CGPoint(
            x: min(max(CGFloat(coordinate.x), 0), 1),
            y: min(max(1 - CGFloat(coordinate.y), 0), 1)
        )
    }

    private static func studioEnvironment() -> CGImage {
        let width = 256, height = 128
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { preconditionFailure("An 8-bit RGBA bitmap context is always available") }
        let colors = [
            CGColor(gray: 1, alpha: 1), CGColor(gray: 0.55, alpha: 1), CGColor(gray: 0.12, alpha: 1),
        ] as CFArray
        if let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 0.45, 1]) {
            context.drawLinearGradient(
                gradient,
                start: CGPoint(x: 0, y: height),
                end: .zero,
                options: []
            )
        }
        guard let image = context.makeImage() else {
            preconditionFailure("A drawn bitmap context always produces an image")
        }
        return image
    }
}

private extension simd_float4x4 {
    func transformPoint(_ point: SIMD3<Float>) -> SIMD3<Float> {
        let result = self * SIMD4(point, 1)
        return SIMD3(result.x, result.y, result.z) / result.w
    }

    func transformVector(_ vector: SIMD3<Float>) -> SIMD3<Float> {
        let result = self * SIMD4(vector, 0)
        return SIMD3(result.x, result.y, result.z)
    }
}
