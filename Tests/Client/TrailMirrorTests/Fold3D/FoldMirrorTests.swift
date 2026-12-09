import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Metal
import TrailMedia
import simd
import Testing
import TrailMirror

@Suite("Fold mirror geometry")
struct FoldMirrorTests {
    @Test("Hinge timeline inverts a non-linear clip")
    func timelineInverts() throws {
        // 180 → 0 with an eased (non-linear) profile.
        let angles = (0 ... 20).map { 180 * (1 - pow(Double($0) / 20, 1.6)) }
        let timeline = try #require(FoldHingeTimeline(sampleInterval: 0.25, angles: angles))
        for angle in stride(from: 0.0, through: 180, by: 7.5) {
            let time = timeline.clipTime(forHingeAngle: angle)
            #expect(abs(timeline.hingeAngle(atClipTime: time) - angle) < 0.000_1)
        }
        #expect(timeline.clipTime(forHingeAngle: 200) == 0)
        #expect(timeline.clipTime(forHingeAngle: -5) == timeline.duration)
    }

    @Test("Hinge timeline stops at the closed end and rejects a reversal")
    func timelineTrimsAndRejects() throws {
        let held = try #require(FoldHingeTimeline(sampleInterval: 1, angles: [180, 90, 0, 0, 0]))
        #expect(held.angles.count == 3)
        #expect(FoldHingeTimeline(sampleInterval: 1, angles: [180, 60, 120, 0]) == nil)
    }

    @Test("The automatic fixed half holds the right half nearly closed, the middle further open")
    func automaticFixedHalf() {
        #expect(FoldReferenceHalf.automatic(hingeAngle: 0) == .right)
        #expect(FoldReferenceHalf.automatic(hingeAngle: 44.9) == .right)
        #expect(FoldReferenceHalf.automatic(hingeAngle: 45) == .middle)
        #expect(FoldReferenceHalf.automatic(hingeAngle: 180) == .middle)
        // The tent turns about the middle at any angle.
        #expect(FoldReferenceHalf.automatic(hingeAngle: 20, placement: .tent) == .middle)
        #expect(FoldReferenceHalf.automaticShare(hingeAngle: 20, placement: .tent) == 0.5)
        // Turned from its own orientation, the tent shows as the folded device opening.
        #expect(FoldReferenceHalf.automatic(hingeAngle: 50, placement: .tent, holding: "portrait") == .right)
        #expect(FoldReferenceHalf.automatic(hingeAngle: 50, placement: .tent, holding: "landscapeLeft") == .middle)
        // Half round, it is the tent upside down.
        #expect(FoldReferenceHalf.automatic(hingeAngle: 50, placement: .tent, holding: "landscapeRight") == .middle)
        // The laptop rests on its base, the right half, at any angle.
        #expect(FoldReferenceHalf.automatic(hingeAngle: 110, placement: .laptop) == .right)
        #expect(FoldReferenceHalf.automaticShare(hingeAngle: 110, placement: .laptop) == 0)
    }

    @Test("The automatic share eases from the right half's to the middle's, never jumping")
    func automaticShareIsContinuous() {
        #expect(FoldReferenceHalf.automaticShare(hingeAngle: 0) == 0)
        #expect(FoldReferenceHalf.automaticShare(hingeAngle: 30) == 0)
        #expect(FoldReferenceHalf.automaticShare(hingeAngle: 45) == 0.25)
        #expect(FoldReferenceHalf.automaticShare(hingeAngle: 60) == 0.5)
        #expect(FoldReferenceHalf.automaticShare(hingeAngle: 180) == 0.5)
        let steps = stride(from: 0.0, through: 180, by: 0.5).map { FoldReferenceHalf.automaticShare(hingeAngle: $0) }
        #expect(zip(steps, steps.dropFirst()).allSatisfy { $1 >= $0 && $1 - $0 < 0.02 })
    }

    @Test("A grip drag takes the angle whose edge lands under the pointer, without leaping")
    func edgeDragFollowsThePointer() {
        // An edge moving 2 points left per degree, grabbed at 40°.
        let samples: [CGPoint?] = (0 ... 180).map { CGPoint(x: 400 - 2 * Double($0), y: 100) }
        let grabbed = FoldEdgeDrag(start: CGPoint(x: 320, y: 100), samples: samples, angle: 40)
        var drag = grabbed
        #expect(abs(drag.move(to: CGPoint(x: 300, y: 100)) - 50) < 0.01)
        // A little off the edge's path, the nearest point along it (the toll may hold it back).
        drag = grabbed
        #expect((50 ... 50.5).contains(drag.move(to: CGPoint(x: 299, y: 110))))
        // Pulled far past where the edge can go, the drag opens or shuts all the way.
        drag = grabbed
        #expect(drag.move(to: CGPoint(x: 900, y: 100)) == 0)
        drag = grabbed
        #expect(drag.move(to: CGPoint(x: -500, y: 100)) == 180)
    }

    @Test("A grip drag reaches flat and stays there however far the pull goes on")
    func edgeDragReachesTheEnds() {
        // Near flat the edge creeps 0.1 point per degree.
        let creeping: [CGPoint?] = (0 ... 180).map { degree -> CGPoint? in
            let angle = Double(degree)
            let x: Double = angle < 150 ? 400 - 2 * angle : 100 - 0.1 * (angle - 150)
            return CGPoint(x: x, y: 100)
        }
        var nearFlat = FoldEdgeDrag(start: CGPoint(x: 99, y: 100), samples: creeping, angle: 160)
        #expect(nearFlat.move(to: CGPoint(x: 80, y: 100)) == 180)
        // A narrow view: the edge goes down to 300 by 60° and comes back up to 200 at flat as the
        // refitted device shrinks. A pull down carries on to flat and holds it, never closing.
        let turning: [CGPoint?] = (0 ... 180).map { degree -> CGPoint? in
            let angle = Double(degree)
            let y: Double = angle <= 60 ? 100 + angle * 200 / 60 : 300 - (angle - 60) * 100 / 120
            return CGPoint(x: 100, y: y)
        }
        var narrow = FoldEdgeDrag(start: CGPoint(x: 100, y: 100), samples: turning, angle: 0)
        var angles: [Double] = []
        for y in stride(from: 100.0, through: 900, by: 10) { angles.append(narrow.move(to: CGPoint(x: 100, y: y))) }
        #expect(zip(angles, angles.dropFirst()).allSatisfy { $1 >= $0 })
        #expect(angles.last == 180)
    }

    @Test("Texture rotation follows the panel's measured content rotation")
    func textureRotation() {
        // Live: inner held portrait cR=1, held landscape-left cR=0, cover cR=0.
        #expect(FoldPresentation.textureRotation(panel: .inner, contentRotation: .clockwise90, device: .iPhoneDuo) == .none)
        #expect(FoldPresentation.textureRotation(panel: .inner, contentRotation: .none, device: .iPhoneDuo) == .clockwise90)
        #expect(FoldPresentation.textureRotation(panel: .cover, contentRotation: .none, device: .iPhoneDuo) == .none)
    }

    @Test("The device is shown the way the lit panel's interface is drawn")
    func interfaceOrientation() {
        // Live, iPhone Duo (Xcode 27.2): inner portrait cR=1, inner landscape-left cR=0, cover
        // landscape-left cR=3 — and the cover keeps cR=3 held landscape-right (the app keeps one
        // landscape), which must not show upside down.
        #expect(FoldPresentation.interfaceOrientation(panel: .inner, contentRotation: .clockwise90, device: .iPhoneDuo) == "portrait")
        #expect(FoldPresentation.interfaceOrientation(panel: .inner, contentRotation: .none, device: .iPhoneDuo) == "landscapeLeft")
        #expect(FoldPresentation.interfaceOrientation(panel: .cover, contentRotation: .counterClockwise90, device: .iPhoneDuo) == "landscapeLeft")
        #expect(FoldPresentation.interfaceOrientation(panel: .cover, contentRotation: .clockwise90, device: .iPhoneDuo) == "landscapeRight")
        #expect(FoldPresentation.interfaceOrientation(panel: .cover, contentRotation: .clockwise180, device: .iPhoneDuo) == "portraitUpsideDown")
        #expect(FoldPresentation.interfaceOrientation(panel: .cover, contentRotation: .none, device: .iPhoneDuo) == "portrait")
    }

    @Test("Texture points map back to the frame shown there")
    func framePointInvertsRotation() throws {
        for rotation in [ScreenContentRotation.none, .clockwise90, .clockwise180, .counterClockwise90] {
            // The display transform rotates frame → texture exactly as the GPU write does.
            let display = try #require(ScreenCoordinateTransform(
                sourceSize: CGSize(width: 1, height: 1),
                viewportSize: CGSize(width: 1, height: 1),
                rotation: rotation
            ))
            let frame = CGPoint(x: 0.2, y: 0.7)
            let texture = display.viewPoint(fromNormalizedDevicePoint: frame)
            let back = FoldPresentation.framePoint(forTexturePoint: texture, rotation: rotation)
            #expect(abs(back.x - frame.x) < 0.000_001)
            #expect(abs(back.y - frame.y) < 0.000_001)
        }
    }

    @Test("The view-axis turn is the held orientation, then X, then Y")
    func sceneRotation() {
        let open = FoldSceneRotation(x: 0, y: 0, reference: .right)
        // Landscape-left turns the hinge (vertical, +y) to horizontal pointing left.
        #expect(simd_distance(open.quaternion(holding: "landscapeLeft").act([0, 1, 0]), [-1, 0, 0]) < 0.000_1)
        #expect(simd_distance(open.quaternion(holding: "landscapeRight").act([0, 1, 0]), [1, 0, 0]) < 0.000_1)
        #expect(simd_distance(open.quaternion(holding: "portraitUpsideDown").act([0, 1, 0]), [0, -1, 0]) < 0.000_1)
        // Unknown or missing orientation reads as portrait.
        #expect(simd_distance(open.quaternion(holding: nil).act([0, 1, 0]), [0, 1, 0]) < 0.000_1)
        // X after the turn: the screen normal (+z) tilts up toward +y: seen from above.
        let above = FoldSceneRotation(x: -60, y: 0, reference: .left)
        #expect(above.quaternion(holding: "landscapeLeft").act([0, 0, 1]).y > 0.8)
    }

    @Test("Neutral open and closed poses face the lit screen to the camera")
    func restPosesFaceCamera() {
        for angle in [180.0, 0] {
            let pose = FoldPose(hingeAngle: angle, rotation: FoldSceneRotation(x: 0, y: 0, reference: .right), holding: "portrait")
            // The clip's right half keeps the inner face on model +y; at 0° the cover lies on it.
            let normal = FoldPresentation.modelRotation(pose).act(SIMD3<Float>(0, 1, 0))
            #expect(simd_distance(normal, [0, 0, 1]) < 0.000_1)
        }
        #expect(FoldPresentation.snappedHingeAngle(179.2, panel: .inner) == 180)
        #expect(FoldPresentation.snappedHingeAngle(0.6, panel: .cover) == 0)
        #expect(FoldPresentation.snappedHingeAngle(nil, panel: .cover) == 0)
    }

    @MainActor
    @Test("A turn by hand lets go to the nearest official placement, never moving the hinge")
    func turnSnapsToNearestPlacement() {
        let tuning = FoldSceneTuning()
        let rotations: (FoldPoseName, String) -> FoldSceneRotation = { tuning.placement(for: $0, holding: $1) }
        let scene: (FoldPoseName, String) -> simd_quatf = { tuning.scene(for: $0, holding: $1) }
        let start = FoldPose(hingeAngle: 180, rotation: rotations(.open, "portrait"), holding: "portrait")
        func snap(_ turn: FoldTurn, hinge: Double = 180) -> FoldTurnSnap? {
            let turned = FoldPose(hingeAngle: hinge, scene: turn.scene, foldTurnShare: start.foldTurnShare)
            return FoldTurnSnap.nearest(
                to: turned,
                rotations: rotations,
                scene: scene,
                current: (.open, "portrait", nil)
            )
        }
        // A small turn comes back to where it started, keeping the pose, orientation and half.
        var small = FoldTurn(start: start.scene)
        small.pan = CGSize(width: 30, height: -20)
        #expect(snap(small) == FoldTurnSnap(placement: .open, orientation: "portrait", fixedHalf: nil, degrees: snap(small)?.degrees ?? -1))
        // Rolled most of a quarter turn counterclockwise: held landscape-left.
        var rolled = FoldTurn(start: start.scene)
        rolled.roll = 70
        #expect(snap(rolled)?.orientation == "landscapeLeft")
        #expect(snap(rolled)?.placement == .open)
        // Turned near the tent's placement (held landscape-left): the tent.
        let tent = FoldPose(hingeAngle: 50, scene: scene(.tent, "landscapeLeft"), foldTurnShare: 0.5)
        var nearTent = FoldTurn(start: tent.scene)
        nearTent.pan = CGSize(width: 12, height: 8)
        let tentSnap = FoldTurnSnap.nearest(
            to: FoldPose(hingeAngle: 50, scene: nearTent.scene, foldTurnShare: tent.foldTurnShare),
            rotations: rotations,
            scene: scene,
            current: (.laptop, "portrait", nil)
        )
        #expect(tentSnap?.placement == .tent)
        #expect(tentSnap?.orientation == "landscapeLeft")
        // `angle(between:)` is in degrees and Float32 quaternions give acos about 0.07° near zero,
        // so "the same view" is within half a degree.
        // Half round, the tent is the same view upside down.
        let own = scene(.tent, "landscapeLeft")
        let upsideDown = simd_quatf(angle: .pi, axis: [0, 0, 1]) * own
        #expect(FoldTurnSnap.angle(between: scene(.tent, "landscapeRight"), and: upsideDown) < 0.5)
        // A quarter round, the folded device's view held the way the device is.
        let folded = FoldSceneTuning.defaults[.closed]!
        #expect(FoldTurnSnap.angle(between: scene(.tent, "portrait"), and: folded.quaternion(holding: "portrait")) < 0.5)
        // Every snap is one of the official placements.
        for width in stride(from: -400.0, through: 400, by: 80) {
            var turn = FoldTurn(start: start.scene)
            turn.pan = CGSize(width: width, height: width / 2)
            #expect(snap(turn).map { FoldTurnSnap.placements.contains($0.placement) } == true)
        }
    }

    @Test("Pose interpolation slerps the placement with the hinge")
    func poseInterpolation() {
        let open = FoldPose(hingeAngle: 180, rotation: FoldSceneRotation(x: 0, y: 0, reference: .right), holding: "portrait")
        let tall = FoldPose(hingeAngle: 180, rotation: FoldSceneRotation(x: 0, y: 0, reference: .right), holding: "landscapeLeft")
        let half = open.interpolated(to: tall, fraction: 0.5)
        #expect(abs(Double(half.scene.angle) - .pi / 4) < 0.000_1)
        #expect(open.interpolated(to: tall, fraction: 1) == tall)
    }

    @Test("Framing fits every point and never depends on a previous camera")
    func cameraFitting() throws {
        let points: [SIMD3<Float>] = [[-0.08, -0.05, 0], [0.08, 0.05, 0], [0.02, 0.06, 0.04], [-0.01, -0.07, -0.03]]
        let viewSize = CGSize(width: 900, height: 700)
        let camera = try #require(FoldCamera.fitting(points: points, viewSize: viewSize))
        #expect(try #require(FoldCamera.fitting(points: points, viewSize: viewSize)) == camera)
        let bounds = CGRect(origin: .zero, size: viewSize).insetBy(dx: 30, dy: 25)
        for point in points {
            let projected = try #require(camera.project(point, viewSize: viewSize))
            #expect(bounds.insetBy(dx: -1, dy: -1).contains(projected))
        }
        #expect(FoldCamera.fitting(points: [[.nan, 0, 0]], viewSize: viewSize) == nil)
        #expect(FoldCamera.fitting(points: points, viewSize: .zero) == nil)
    }

    @Test("Framing inside an off-center content area keeps every point in that area")
    func cameraFittingContentArea() throws {
        let points: [SIMD3<Float>] = [[-0.08, -0.05, 0], [0.08, 0.05, 0], [0.02, 0.06, 0.04], [-0.01, -0.07, -0.03]]
        let viewSize = CGSize(width: 1100, height: 900)
        // The screen area between a top bar and a bottom toolbar, off the view's center.
        let area = CGRect(x: 32, y: 80, width: 1036, height: 700)
        let camera = try #require(FoldCamera.fitting(points: points, viewSize: viewSize, contentRect: area))
        var projectedPoints: [CGPoint] = []
        for point in points {
            let projected = try #require(camera.project(point, viewSize: viewSize))
            #expect(area.insetBy(dx: -2, dy: -2).contains(projected))
            projectedPoints.append(projected)
        }
        // Framed, not just contained: the points reach close to the area's tight side.
        let minY = projectedPoints.map(\.y).min() ?? 0
        let maxY = projectedPoints.map(\.y).max() ?? 0
        #expect(maxY - minY > area.height * 0.8)
    }

    @Test("Each pose rests at its fixed hinge angle: closed shut, the flat poses flat")
    @MainActor
    func poseHingeAngles() {
        let tuning = FoldSceneTuning()
        #expect(tuning.rotation(for: .closed).hingeAngle == 0)
        #expect(tuning.rotation(for: .open).hingeAngle == 180)
        #expect(tuning.rotation(for: .tent).hingeAngle == 50)
        #expect(tuning.rotation(for: .laptop).hingeAngle == 110)
        #expect(tuning.rotation(for: .book).hingeAngle == 130)
    }

    @Test("Skinned hit returns the texture coordinate under the ray")
    func skinnedHit() throws {
        let mesh = try #require(FoldSkinnedMesh(
            positions: [[0, 0, 0], [2, 0, 0], [0, 1, 0], [2, 1, 0]],
            jointIndices: [0, 0, 0, 0],
            jointWeights: [1, 1, 1, 1],
            triangles: [0, 1, 2, 1, 3, 2],
            textureCoordinates: [[0, 0], [1, 0], [0, 1], [1, 1]]
        ))
        // The joint lifts the quad by 1 along z.
        var lift = matrix_identity_float4x4
        lift.columns.3 = [0, 0, 1, 1]
        let skinned = mesh.skinned(with: [lift])
        let hit = try #require(mesh.nearestHit(origin: [1.5, 0.25, 5], direction: [0, 0, -1], skinnedPositions: skinned))
        #expect(abs(hit.distance - 4) < 0.000_1)
        let coordinate = try #require(mesh.textureCoordinate(at: hit))
        #expect(simd_distance(coordinate, [0.75, 0.25]) < 0.000_1)
        let fit = try #require(FoldSkinnedMesh.planarFit(positions: skinned, textureCoordinates: mesh.textureCoordinates ?? []))
        #expect(simd_distance(fit([0.5, 0.5]), [1, 0.5, 1]) < 0.000_1)
    }
}

@MainActor
@Suite("Fold mirror against the installed model", .serialized)
struct FoldMirrorModelTests {
    @Test("A click maps through the posed model to the texture point it shows")
    func clickRoundTrip() async throws {
        guard let url = await FoldModelLocator.modelURL() else { return }
        let asset = try await FoldModelAsset.load(from: url, shell: .light)
        #expect(abs(asset.timeline.openAngle - 180) < 0.01)
        #expect(asset.timeline.closedAngle < 1)
        let renderer = try await FoldSceneRenderer(asset: asset)
        let viewSize = CGSize(width: 1_000, height: 760)
        let cases: [(FoldPose, FoldPanel)] = [
            (FoldPose(hingeAngle: 130, rotation: FoldSceneTuning.defaults[.book]!, holding: "portrait"), .inner),
            (FoldPose(hingeAngle: 110, rotation: FoldSceneTuning.defaults[.laptop]!, holding: "landscapeRight"), .inner),
            (FoldPose(hingeAngle: 69, rotation: FoldSceneTuning.defaults[.tent]!, holding: "landscapeLeft"), .cover),
            (FoldPose(hingeAngle: 0, rotation: FoldSceneTuning.defaults[.closed]!, holding: "portrait"), .cover),
            (FoldPose(hingeAngle: 180, rotation: FoldSceneTuning.defaults[.open]!, holding: "landscapeLeft"), .inner),
        ]
        for (pose, panel) in cases {
            renderer.apply(pose)
            let camera = try #require(FoldCamera.fitting(points: renderer.deviceOutline(), viewSize: viewSize))
            var errors: [Double] = []
            for texture in [CGPoint(x: 0.3, y: 0.4), CGPoint(x: 0.75, y: 0.6), CGPoint(x: 0.5, y: 0.9)] {
                let scene = try #require(renderer.scenePoint(forTexturePoint: texture, panel: panel))
                let view = try #require(camera.project(scene, viewSize: viewSize))
                guard let back = renderer.texturePoint(at: view, camera: camera, viewSize: viewSize, panel: panel)
                else { continue }
                errors.append(hypot(back.x - texture.x, back.y - texture.y))
            }
            #expect(!errors.isEmpty)
            #expect(errors.allSatisfy { $0 < 0.002 }, "pose \(pose) errors \(errors)")
        }
    }

    @Test("The rendered picture puts each texture point where the click mapping expects it")
    func renderedProjectionMatchesMapping() async throws {
        guard let url = await FoldModelLocator.modelURL() else { return }
        let asset = try await FoldModelAsset.load(from: url, shell: .light)
        let renderer = try await FoldSceneRenderer(asset: asset)
        renderer.apply(FoldPose(hingeAngle: 130, rotation: FoldSceneTuning.defaults[.book]!, holding: "portrait"))
        // An upright book frame (2853×2007 shape) with four colored quadrants.
        let frame = try #require(Self.quadrantFrame(width: 1_426, height: 1_003))
        renderer.show(frame, on: .inner, rotation: FoldPresentation.textureRotation(panel: .inner, contentRotation: .clockwise90, device: .iPhoneDuo))

        let viewSize = CGSize(width: 800, height: 600)
        let camera = try #require(FoldCamera.fitting(points: renderer.deviceOutline(), viewSize: viewSize))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: renderer.pixelFormat, width: 800, height: 600, mipmapped: false
        )
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        let target = try #require(renderer.metalDevice.makeTexture(descriptor: descriptor))
        try await renderer.render(camera: camera, into: target)

        // Quadrant centers: red, green / blue, yellow (BGRA bytes).
        let expectations: [(CGPoint, (Int, Int, Int))] = [
            (CGPoint(x: 0.25, y: 0.25), (255, 0, 0)), (CGPoint(x: 0.75, y: 0.25), (0, 255, 0)),
            (CGPoint(x: 0.25, y: 0.75), (0, 0, 255)), (CGPoint(x: 0.75, y: 0.75), (255, 255, 0)),
        ]
        for (texturePoint, (red, green, blue)) in expectations {
            let scene = try #require(renderer.scenePoint(forTexturePoint: texturePoint, panel: .inner))
            let view = try #require(camera.project(scene, viewSize: viewSize))
            var pixel = [UInt8](repeating: 0, count: 4)
            target.getBytes(
                &pixel,
                bytesPerRow: 4,
                from: MTLRegionMake2D(Int(view.x), Int(view.y), 1, 1),
                mipmapLevel: 0
            )
            #expect(abs(Int(pixel[2]) - red) < 40 && abs(Int(pixel[1]) - green) < 40 && abs(Int(pixel[0]) - blue) < 40,
                    "texture \(texturePoint) at view \(view) rendered \(pixel)")
            // And the click mapping inverts it.
            let back = try #require(renderer.texturePoint(at: view, camera: camera, viewSize: viewSize, panel: .inner))
            #expect(hypot(back.x - texturePoint.x, back.y - texturePoint.y) < 0.003)
        }
    }

    /// Renders every pose's default placement to PNGs when `TRAIL_FOLD_GALLERY` names a
    /// directory (pass `TEST_RUNNER_TRAIL_FOLD_GALLERY` to xcodebuild); a visual check, no-op otherwise.
    @Test("Pose gallery renders when requested")
    func poseGallery() async throws {
        guard let directory = ProcessInfo.processInfo.environment["TRAIL_FOLD_GALLERY"],
              let url = await FoldModelLocator.modelURL()
        else { return }
        let asset = try await FoldModelAsset.load(from: url, shell: .light)
        let renderer = try await FoldSceneRenderer(asset: asset)
        let inner = try #require(Self.quadrantFrame(width: 1_426, height: 1_003))
        let cover = try #require(Self.quadrantFrame(width: 699, height: 1_017))
        renderer.show(inner, on: .inner, rotation: .none)
        renderer.show(cover, on: .cover, rotation: .none)
        let viewSize = CGSize(width: 800, height: 600)
        let angles: [FoldPoseName: Double] = [.closed: 0, .tent: 50, .laptop: 110, .book: 130, .open: 180]
        for pose in FoldPoseName.allCases {
            let rotation = FoldSceneTuning.defaults[pose]!
            let held = rotation.orientation ?? pose.presetOrientation
            renderer.apply(FoldPose(hingeAngle: angles[pose] ?? 180, rotation: rotation, holding: held))
            let camera = try #require(FoldCamera.fitting(points: renderer.deviceOutline(), viewSize: viewSize))
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: renderer.pixelFormat, width: 800, height: 600, mipmapped: false
            )
            descriptor.usage = [.renderTarget, .shaderRead]
            descriptor.storageMode = .shared
            let target = try #require(renderer.metalDevice.makeTexture(descriptor: descriptor))
            try await renderer.render(camera: camera, into: target)
            var bytes = [UInt8](repeating: 0, count: 800 * 600 * 4)
            target.getBytes(&bytes, bytesPerRow: 800 * 4, from: MTLRegionMake2D(0, 0, 800, 600), mipmapLevel: 0)
            let image = try #require(bytes.withUnsafeMutableBytes { buffer in
                CGContext(
                    data: buffer.baseAddress, width: 800, height: 600, bitsPerComponent: 8, bytesPerRow: 800 * 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                )?.makeImage()
            })
            let destination = try #require(CGImageDestinationCreateWithURL(
                URL(fileURLWithPath: directory).appendingPathComponent("\(pose.rawValue).png") as CFURL,
                "public.png" as CFString, 1, nil
            ))
            CGImageDestinationAddImage(destination, image, nil)
            #expect(CGImageDestinationFinalize(destination))
        }
    }

    private static func quadrantFrame(width: Int, height: Int) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                  attributes as CFDictionary, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0 ..< height {
            let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt8.self)
            for x in 0 ..< width {
                let top = y < height / 2, left = x < width / 2
                let (r, g, b): (UInt8, UInt8, UInt8) = switch (top, left) {
                case (true, true): (255, 0, 0)
                case (true, false): (0, 255, 0)
                case (false, true): (0, 0, 255)
                case (false, false): (255, 255, 0)
                }
                row[x * 4] = b; row[x * 4 + 1] = g; row[x * 4 + 2] = r; row[x * 4 + 3] = 255
            }
        }
        return buffer
    }
}
