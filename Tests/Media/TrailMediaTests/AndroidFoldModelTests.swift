import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import AppKit
import Metal
import RealityKit
import simd
import Testing
@testable import TrailMedia

/// Deterministic generator (SplitMix64) so randomized checks replay the same rays.
private struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// The rigid Android fold model against the same renderer, camera and click mapping as the
/// iPhone Duo. Skipped when the AOSP skin is not installed (`$ANDROID_HOME/skins/pixel_9_pro_fold`).
@MainActor
@Suite("Android fold model")
struct AndroidFoldModelTests {
    nonisolated private static let specs: [AndroidFoldModelSpec] = [.pixel9ProFold, .pixelFold, .pixel10ProFold]

    /// The skin art cut into glass is the cost of building a model (about 2 s in Debug) and it is
    /// immutable and `Sendable`: prepared once per spec, then every test builds its own fresh model
    /// (and renderer) from it, so no test sees another's pose, finish or screens.
    private static let glassCache = GlassCache()

    private static func model(
        _ spec: AndroidFoldModelSpec = .pixel9ProFold, shell: FoldShellColor = .light
    ) async throws -> AndroidFoldModel? {
        guard let skin = spec.locateSkin() else { return nil }
        let glass = try await glassCache.glass(spec: spec, skinDirectory: skin)
        return try await AndroidFoldModel(spec: spec, glass: glass, shell: shell)
    }

    private actor GlassCache {
        typealias Glass = (cover: AndroidFoldModel.GlassArt, inner: AndroidFoldModel.GlassArt)
        private var tasks: [String: Task<Glass, any Error>] = [:]

        func glass(spec: AndroidFoldModelSpec, skinDirectory: URL) async throws -> Glass {
            if let task = tasks[spec.skinName] { return try await task.value }
            let task = Task.detached { try await AndroidFoldModel.preparedGlass(spec: spec, skinDirectory: skinDirectory) }
            tasks[spec.skinName] = task
            return try await task.value
        }
    }

    @Test("Each panel's mounting: the Duo's inner buffer turns once, the Pixel's never")
    func mountings() {
        #expect(FoldDeviceModel.iPhoneDuo.mounting(.inner) == 1)
        #expect(FoldDeviceModel.iPhoneDuo.mounting(.cover) == 0)
        #expect(FoldDeviceModel.pixel9ProFold.mounting(.inner) == 0)
        #expect(FoldDeviceModel.pixel9ProFold.mounting(.cover) == 0)
        #expect(FoldDeviceModel.pixelFold.mounting(.inner) == 0)
        #expect(FoldDeviceModel.pixelFold.mounting(.cover) == 0)
        #expect(FoldPresentation.textureRotation(panel: .inner, contentRotation: .none, device: .pixel9ProFold) == .none)
        #expect(FoldPresentation.interfaceOrientation(panel: .inner, contentRotation: .none, device: .pixel9ProFold) == "portrait")
    }

    @Test("The spec reads like the installed skin: the layouts' display, the art's own size", arguments: specs)
    func specMatchesSkinLayouts(spec: AndroidFoldModelSpec) throws {
        guard let skin = spec.locateSkin() else { return }
        func numbers(_ file: String) throws -> [String: [Double]] {
            let text = try String(contentsOf: skin.appendingPathComponent(file), encoding: .utf8)
            var values: [String: [Double]] = [:]
            for line in text.split(separator: "\n") {
                let words = line.split(separator: " ")
                guard words.count == 2, let number = Double(words[1]) else { continue }
                values[String(words[0]), default: []].append(number)
            }
            return values
        }
        for (face, file) in [(spec.cover, "closed/layout"), (spec.inner, "default/layout")] {
            let values = try numbers(file)
            #expect(values["width"]?.contains(face.screenWidth) == true)
            #expect(values["height"]?.contains(face.screenHeight) == true)
            // The face is the image the Emulator draws: the Pixel 10 Pro Fold's layouts repeat the
            // Pixel 9 Pro Fold's canvas sizes, not its own images'.
            let source = try #require(CGImageSourceCreateWithURL(skin.appendingPathComponent(face.art) as CFURL, nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(Double(image.width) == face.artWidth)
            #expect(Double(image.height) == face.artHeight)
            #expect(values["x"]?.contains(face.screenX) == true)
            #expect(values["y"]?.contains(face.screenY) == true)
        }
    }

    @Test("Each Android fold maps to its own spec, by the AVD's hardware profile")
    func specsByHardwareModel() {
        #expect(FoldDeviceModel(hardwareModel: "pixel_fold") == .pixelFold)
        #expect(FoldDeviceModel.pixelFold.androidSpec == .pixelFold)
        #expect(FoldDeviceModel(hardwareModel: "pixel_10_pro_fold") == .pixel10ProFold)
        #expect(FoldDeviceModel.pixel10ProFold.androidSpec == .pixel10ProFold)
        #expect(FoldDeviceModel.pixel9ProFold.androidSpec == .pixel9ProFold)
        #expect(FoldDeviceModel.iPhoneDuo.androidSpec == nil)
        for spec in Self.specs { #expect(spec.device.androidSpec == spec) }
    }

    @Test("The art Trail downloaded is found when the SDK has no skin, newest commit first")
    func locatesDownloadedArt() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("fold-art-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let art = root.appendingPathComponent("device-art/abc123/pixel_fold", isDirectory: true)
        for face in ["closed", "default"] {
            let folder = art.appendingPathComponent(face, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("webp".utf8).write(to: folder.appendingPathComponent("back.webp"))
        }
        // The Android Studio default SDK may hold a pixel_fold skin on this Mac; it would win.
        let defaultSkin = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Android/sdk/skins/pixel_fold/closed/back.webp")
        guard !FileManager.default.fileExists(atPath: defaultSkin.path) else { return }
        let noSDK = ["ANDROID_HOME": root.appendingPathComponent("no-sdk").path]
        let found = AndroidFoldModelSpec.pixelFold.locateSkin(
            environment: noSDK,
            downloadedArtRoots: [root.appendingPathComponent("device-art", isDirectory: true)]
        )
        #expect(found?.standardizedFileURL == art.standardizedFileURL)
    }

    @Test("TRAIL_ANDROID_FOLD_SKIN stands only for the spec of the skin it names")
    func overrideNamesOneSkin() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("fold-override-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let skin = root.appendingPathComponent("pixel_fold", isDirectory: true)
        for face in ["closed", "default"] {
            let folder = skin.appendingPathComponent(face, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("webp".utf8).write(to: folder.appendingPathComponent("back.webp"))
        }
        let environment = ["TRAIL_ANDROID_FOLD_SKIN": skin.path, "ANDROID_HOME": root.appendingPathComponent("no-sdk").path]
        #expect(AndroidFoldModelSpec.pixelFold.locateSkin(environment: environment, downloadedArtRoots: [])?.standardizedFileURL
            == skin.standardizedFileURL)
        #expect(AndroidFoldModelSpec.pixel9ProFold.locateSkin(environment: environment, downloadedArtRoots: [])?.lastPathComponent
            != "pixel_fold")
    }

    @Test("Both halves are equally wide and about as wide as the cover: the back never sticks out past the front", arguments: specs)
    @MainActor
    func halvesMatchTheCover(spec: AndroidFoldModelSpec) {
        let geometry = AndroidFoldModel.Geometry(spec)
        let cover = Float(spec.cover.artWidth) * geometry.coverScale
        // The halves: 0.1 cm, the art's shadow margins differ by a few pixels; the Pixel Fold's
        // AVD hinge (1080 of 2208) made them 0.37 cm apart, the back sticking out folded.
        #expect(abs(geometry.leftWidth - geometry.rightWidth) < 0.1)
        // The cover may be a little wider: it spans the spine's bulge (Pixel 10 Pro Fold 76.3 mm
        // folded against 75.2 mm per half open).
        #expect(abs(geometry.leftWidth - cover) < 0.2)
        #expect(abs(geometry.rightWidth - cover) < 0.2)
    }

    @Test("The halves meet at the hinge open and stack without touching closed", arguments: specs)
    func rigidFold(spec: AndroidFoldModelSpec) async throws {
        guard let model = try await Self.model(spec) else { return }
        let open = model.pose(hingeAngle: 180)
        let inner = try #require(model.screens[.inner])
        let flat = inner.skinned(with: open)
        // Flat open, the inner display is one plane.
        let heights = Set(flat.map { ($0.y * 1_000).rounded() })
        #expect(heights.count == 1)
        // Closed, the folding half lies above the still one, the gap between them.
        let closed = model.pose(hingeAngle: 0)
        let body = model.body.skinned(with: closed)
        let leftTop = zip(body, model.body.jointIndices).filter { $0.1 == AndroidFoldModel.Joint.left.rawValue }.map(\.0.y)
        let rightTop = zip(body, model.body.jointIndices).filter { $0.1 == AndroidFoldModel.Joint.right.rawValue && $0.0.y > -0.2 }.map(\.0.y)
        #expect((leftTop.min() ?? 0) > (rightTop.max() ?? 1) - 0.000_1)
        // The cover faces up (+y) closed, over the still half.
        let cover = try #require(model.screens[.cover]).skinned(with: closed)
        #expect(cover.allSatisfy { $0.x > 0 })
    }

    @Test("The body takes the Mac's finish: Obsidian dark, Porcelain light, screens untouched")
    func finishFollowsAppearance() async throws {
        let spec = AndroidFoldModelSpec.pixel9ProFold
        guard let model = try await Self.model(spec, shell: .dark) else { return }
        func tint(_ name: String) throws -> SIMD3<Double> {
            let entity = try #require(model.root.findEntity(named: name) as? ModelEntity)
            let material = try #require(entity.model?.materials.first as? PhysicallyBasedMaterial)
            let color = try #require(material.baseColor.tint.usingColorSpace(.sRGB))
            return SIMD3(Double(color.redComponent), Double(color.greenComponent), Double(color.blueComponent))
        }
        func close(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Bool { simd_length(a - b) < 0.01 }
        let bodyParts = ["right-shell", "left-shell", "spine", "back-glass", "camera-island"]
        for part in bodyParts { #expect(close(try tint(part), spec.darkFinish.body), "\(part)") }
        let screen = try #require(model.root.findEntity(named: "right-inner-screen") as? ModelEntity)
        let screenMaterial = screen.model?.materials.first
        model.applyFinish(.light)
        #expect(model.shell == .light)
        for part in bodyParts { #expect(close(try tint(part), spec.lightFinish.body), "\(part)") }
        // And back: dark → light → dark ends dark (the mirror once kept the light body).
        model.applyFinish(.dark)
        #expect(model.shell == .dark)
        for part in bodyParts { #expect(close(try tint(part), spec.darkFinish.body), "\(part)") }
        model.applyFinish(.light)
        #expect((screen.model?.materials.first as? UnlitMaterial) != nil && screenMaterial is UnlitMaterial)
        #expect(close(try tint("camera-lens-bars"), SIMD3(repeating: 0.02)))
    }

    @Test("The camera island is a raised block at the measured place, its bars on its face")
    func cameraIsland() async throws {
        guard let model = try await Self.model() else { return }
        _ = model.pose(hingeAngle: 180)
        let spec = model.spec
        let island = try #require(model.root.findEntity(named: "camera-island"))
        let bounds = island.visualBounds(relativeTo: model.meshSpace)
        let halfWidth = Float((spec.inner.artWidth - spec.inner.screenX - spec.innerHingeX) / spec.inner.artHeight * spec.heightMillimetres / 10)
        // Centimetres in mesh space.
        #expect(abs(bounds.extents.x - Float(spec.camera.width / 10)) < 0.01)
        #expect(abs(bounds.extents.z - Float(spec.camera.height / 10)) < 0.01)
        #expect(abs(bounds.max.x - (halfWidth - Float(spec.camera.fromOuterEdge / 10))) < 0.01)
        #expect(abs(bounds.min.z - (-Float(spec.heightMillimetres / 20) + Float(spec.camera.fromTop / 10))) < 0.01)
        let back = -Float(spec.halfThicknessMillimetres / 20)
        #expect(abs(bounds.min.y - (back - Float(spec.camera.protrusion / 10))) < 0.002)
        // The lens bars sit inside the block, on its face.
        let bars = try #require(model.root.findEntity(named: "camera-lens-bars")).visualBounds(relativeTo: model.meshSpace)
        #expect(bars.min.x > bounds.min.x && bars.max.x < bounds.max.x)
        #expect(bars.min.z > bounds.min.z && bars.max.z < bounds.max.z)
        #expect(bars.max.y < bounds.min.y + 0.001)
    }

    @Test("A click maps through the posed Android model to the texture point it shows")
    func clickRoundTrip() async throws {
        guard let model = try await Self.model() else { return }
        let renderer = try await FoldSceneRenderer(model: model)
        let viewSize = CGSize(width: 1_000, height: 760)
        let cases: [(FoldPose, FoldPanel)] = [
            (FoldPose(hingeAngle: 130, rotation: FoldSceneTuning.defaults[.book]!, holding: "portrait"), .inner),
            (FoldPose(hingeAngle: 110, rotation: FoldSceneTuning.defaults[.laptop]!, holding: "landscapeRight"), .inner),
            (FoldPose(hingeAngle: 69, rotation: FoldSceneTuning.defaults[.tent]!, holding: "landscapeLeft"), .cover),
            (FoldPose(hingeAngle: 0, rotation: FoldSceneTuning.defaults[.closed]!, holding: "portrait"), .cover),
            (FoldPose(hingeAngle: 180, rotation: FoldSceneTuning.defaults[.open]!, holding: "portrait"), .inner),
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
            #expect(!errors.isEmpty, "pose \(pose)")
            #expect(errors.allSatisfy { $0 < 0.002 }, "pose \(pose) errors \(errors)")
        }
    }

    @Test("The indexed hit test finds what every triangle finds, and stops early for occlusion")
    func indexedHitMatchesBruteForce() async throws {
        guard let model = try await Self.model() else { return }
        let skin = model.pose(hingeAngle: 110)
        let positions = model.body.skinned(with: skin)
        let index = model.body.hitIndex(skinnedPositions: positions)
        // A fixed seed: the same 500 rays every run, so a failure reproduces.
        var generator = SplitMix64(seed: 0x7241_11)
        var hits = 0
        for _ in 0 ..< 500 {
            let origin = SIMD3<Float>(.random(in: -12 ... 12, using: &generator), .random(in: -12 ... 12, using: &generator), 40)
            let target = SIMD3<Float>(.random(in: -8 ... 8, using: &generator), .random(in: -8 ... 8, using: &generator), .random(in: -3 ... 3, using: &generator))
            let direction = simd_normalize(target - origin)
            let brute = model.body.nearestHit(origin: origin, direction: direction, skinnedPositions: positions)
            let indexed = model.body.nearestHit(origin: origin, direction: direction, skinnedPositions: positions, index: index)
            #expect(brute?.triangle == indexed?.triangle)
            if let brute {
                hits += 1
                let occluded = model.body.nearestHit(origin: origin, direction: direction, skinnedPositions: positions,
                                                     index: index, closerThan: brute.distance + 0.01, firstOnly: true)
                #expect(occluded != nil)
                let clear = model.body.nearestHit(origin: origin, direction: direction, skinnedPositions: positions,
                                                  index: index, closerThan: brute.distance - 0.01, firstOnly: true)
                #expect(clear == nil)
            }
        }
        #expect(hits > 25)
    }

    @Test("A drag across the hinge keeps hitting the inner screen in every open pose")
    func dragAcrossTheHinge() async throws {
        guard let model = try await Self.model() else { return }
        let renderer = try await FoldSceneRenderer(model: model)
        let viewSize = CGSize(width: 1_000, height: 760)
        let poses: [FoldPose] = [
            FoldPose(hingeAngle: 180, rotation: FoldSceneTuning.defaults[.open]!, holding: "portrait"),
            FoldPose(hingeAngle: 130, rotation: FoldSceneTuning.defaults[.book]!, holding: "portrait"),
            FoldPose(hingeAngle: 110, rotation: FoldSceneTuning.defaults[.laptop]!, holding: "landscapeRight"),
        ]
        for pose in poses {
            renderer.apply(pose)
            let camera = try #require(FoldCamera.fitting(points: renderer.deviceOutline(), viewSize: viewSize))
            var misses: [String] = []
            for y in [0.25, 0.5, 0.75] {
                // The view segment between two texture points either side of the hinge.
                let left = try #require(renderer.scenePoint(forTexturePoint: CGPoint(x: 0.4, y: y), panel: .inner))
                let right = try #require(renderer.scenePoint(forTexturePoint: CGPoint(x: 0.6, y: y), panel: .inner))
                let from = try #require(camera.project(left, viewSize: viewSize))
                let to = try #require(camera.project(right, viewSize: viewSize))
                for step in 0 ... 100 {
                    let t = CGFloat(step) / 100
                    let view = CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
                    if renderer.texturePoint(at: view, camera: camera, viewSize: viewSize, panel: .inner) == nil {
                        misses.append("y=\(y) t=\(t)")
                    }
                }
            }
            #expect(misses.isEmpty, "hinge \(pose.hingeAngle): \(misses.count) misses, first \(misses.prefix(4))")
        }
    }

    @Test("The rendered body follows the finish both ways: dark, light, dark again")
    func renderedFinishRoundTrip() async throws {
        guard let model = try await Self.model(shell: .dark) else { return }
        let renderer = try await FoldSceneRenderer(model: model)
        renderer.apply(FoldPose(hingeAngle: 180, rotation: FoldSceneTuning.defaults[.open]!, holding: "portrait"))
        let viewSize = CGSize(width: 400, height: 300)
        let camera = try #require(FoldCamera.fitting(points: renderer.deviceOutline(), viewSize: viewSize))
        func brightness() async throws -> Double {
            let target = try #require(Self.target(renderer, width: 400, height: 300))
            try await renderer.render(camera: camera, into: target)
            var pixels = [UInt8](repeating: 0, count: 400 * 300 * 4)
            target.getBytes(&pixels, bytesPerRow: 400 * 4, from: MTLRegionMake2D(0, 0, 400, 300), mipmapLevel: 0)
            var sum = 0.0
            for index in stride(from: 0, to: pixels.count, by: 4) {
                sum += Double(pixels[index]) + Double(pixels[index + 1]) + Double(pixels[index + 2])
            }
            return sum / Double(400 * 300 * 3)
        }
        let dark = try await brightness()
        model.applyFinish(.light)
        let light = try await brightness()
        model.applyFinish(.dark)
        let darkAgain = try await brightness()
        #expect(light > dark + 2, "dark \(dark) light \(light)")
        #expect(abs(darkAgain - dark) < 1, "dark \(dark) light \(light) dark again \(darkAgain)")
    }

    @Test("The rendered Android picture puts each texture point where the click mapping expects it")
    func renderedProjectionMatchesMapping() async throws {
        guard let model = try await Self.model() else { return }
        let renderer = try await FoldSceneRenderer(model: model)
        renderer.apply(FoldPose(hingeAngle: 130, rotation: FoldSceneTuning.defaults[.book]!, holding: "portrait"))
        let frame = try #require(Self.quadrantFrame(width: 1_038, height: 1_076))
        renderer.show(frame, on: .inner, rotation: FoldPresentation.textureRotation(panel: .inner, contentRotation: .none, device: .pixel9ProFold))
        let viewSize = CGSize(width: 800, height: 600)
        let camera = try #require(FoldCamera.fitting(points: renderer.deviceOutline(), viewSize: viewSize))
        let target = try #require(Self.target(renderer, width: 800, height: 600))
        try await renderer.render(camera: camera, into: target)
        let expectations: [(CGPoint, (Int, Int, Int))] = [
            (CGPoint(x: 0.25, y: 0.25), (255, 0, 0)), (CGPoint(x: 0.75, y: 0.25), (0, 255, 0)),
            (CGPoint(x: 0.25, y: 0.75), (0, 0, 255)), (CGPoint(x: 0.75, y: 0.75), (255, 255, 0)),
        ]
        for (texturePoint, (red, green, blue)) in expectations {
            let scene = try #require(renderer.scenePoint(forTexturePoint: texturePoint, panel: .inner))
            let view = try #require(camera.project(scene, viewSize: viewSize))
            var pixel = [UInt8](repeating: 0, count: 4)
            target.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(Int(view.x), Int(view.y), 1, 1), mipmapLevel: 0)
            #expect(abs(Int(pixel[2]) - red) < 40 && abs(Int(pixel[1]) - green) < 40 && abs(Int(pixel[0]) - blue) < 40,
                    "texture \(texturePoint) at view \(view) rendered \(pixel)")
        }
    }

    /// Renders both devices at every pose to PNGs when `TRAIL_FOLD_GALLERY` names a directory;
    /// a visual check, no-op otherwise.
    @Test("Gallery renders when requested")
    func gallery() async throws {
        guard let directory = ProcessInfo.processInfo.environment["TRAIL_FOLD_GALLERY"] else { return }
        let angles: [FoldPoseName: Double] = [.closed: 0, .tent: 50, .laptop: 110, .book: 130, .open: 180]
        var renderers: [(String, FoldSceneRenderer, (Int, Int), (Int, Int), FoldDeviceModel)] = []
        // Half each panel's native pixels: Pixel 9 Pro Fold inner 2076×2152, cover 1080×2424;
        // Pixel Fold inner 2208×1840, cover 1080×2092; Pixel 10 Pro Fold inner 2076×2152, cover 1080×2364.
        if let model = try await Self.model(.pixel9ProFold) {
            renderers.append(("android", try await FoldSceneRenderer(model: model), (1_038, 1_076), (540, 1_212), .pixel9ProFold))
        }
        if let model = try await Self.model(.pixelFold) {
            renderers.append(("pixel-fold", try await FoldSceneRenderer(model: model), (1_104, 920), (540, 1_046), .pixelFold))
        }
        if let model = try await Self.model(.pixel10ProFold) {
            renderers.append(("pixel-10-pro-fold", try await FoldSceneRenderer(model: model), (1_038, 1_076), (540, 1_182), .pixel10ProFold))
        }
        if ProcessInfo.processInfo.environment["TRAIL_FOLD_GALLERY_DUO"] != nil,
           let url = await FoldModelLocator.modelURL() {
            let asset = try await FoldModelAsset.load(from: url, shell: .dark)
            renderers.append(("duo", try await FoldSceneRenderer(asset: asset), (1_426, 1_003), (699, 1_017), .iPhoneDuo))
        }
        // The Android model renders in both finishes (Obsidian, Porcelain), recolored in place.
        var passes: [(String, FoldSceneRenderer, (Int, Int), (Int, Int), FoldDeviceModel, FoldShellColor?)] = []
        for entry in renderers {
            if let spec = entry.4.androidSpec {
                for shell in [FoldShellColor.dark, .light] {
                    let finish = spec.finish(shell).name.lowercased()
                    passes.append(("\(entry.0)-\(finish)", entry.1, entry.2, entry.3, entry.4, shell))
                }
            } else {
                passes.append((entry.0, entry.1, entry.2, entry.3, entry.4, nil))
            }
        }
        for (name, renderer, inner, cover, _, shell) in passes {
            if let shell, let model = renderer.model as? AndroidFoldModel { model.applyFinish(shell) }
            let innerFrame = try #require(Self.quadrantFrame(width: inner.0, height: inner.1))
            let coverFrame = try #require(Self.quadrantFrame(width: cover.0, height: cover.1))
            renderer.show(innerFrame, on: .inner, rotation: .none)
            renderer.show(coverFrame, on: .cover, rotation: .none)
            renderer.setBackground(CGColor(gray: 0.93, alpha: 1))
            for pose in FoldPoseName.allCases {
                let rotation = FoldSceneTuning.defaults[pose]!
                let held = rotation.orientation ?? pose.ownOrientation ?? "portrait"
                renderer.apply(FoldPose(hingeAngle: angles[pose] ?? 180, rotation: rotation, holding: held))
                guard let image = try await renderer.image(side: 900, padding: 20) else { continue }
                let url = URL(fileURLWithPath: directory).appendingPathComponent("\(name)-\(pose.rawValue).png")
                let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
                CGImageDestinationAddImage(destination, image, nil)
                #expect(CGImageDestinationFinalize(destination))
            }
            // Extra views of the Android build: the back, the camera island at an angle and a
            // close look at the hinge.
            if shell != nil {
                for (label, hinge, x, y) in [
                    ("back", 0.0, 0.0, 180.0), ("back-angled", 0.0, 25.0, 145.0), ("back-open", 180.0, 0.0, 180.0),
                    ("hinge-90", 90.0, 20.0, -60.0), ("edge-130", 130.0, 70.0, 20.0),
                ] {
                    renderer.apply(FoldPose(
                        hingeAngle: hinge,
                        rotation: FoldSceneRotation(x: x, y: y, reference: hinge == 0 ? .right : .middle),
                        holding: "portrait"
                    ))
                    guard let image = try await renderer.image(side: 900, padding: 20) else { continue }
                    let url = URL(fileURLWithPath: directory).appendingPathComponent("\(name)-\(label).png")
                    let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
                    CGImageDestinationAddImage(destination, image, nil)
                    #expect(CGImageDestinationFinalize(destination))
                }
                // The crease barely folded, on stripes: a column shown twice breaks their rhythm.
                let stripes = try #require(Self.stripedFrame(width: inner.0, height: inner.1))
                renderer.show(stripes, on: .inner, rotation: .none)
                for (label, hinge, x, y) in [
                    ("crease-160", 160.0, 0.0, 35.0), ("crease-140", 140.0, 15.0, -35.0), ("crease-120", 120.0, 0.0, 0.0),
                ] {
                    renderer.apply(FoldPose(
                        hingeAngle: hinge, rotation: FoldSceneRotation(x: x, y: y, reference: .middle), holding: "portrait"
                    ))
                    guard let image = try await renderer.image(side: 900, padding: 20) else { continue }
                    let url = URL(fileURLWithPath: directory).appendingPathComponent("\(name)-\(label).png")
                    let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
                    CGImageDestinationAddImage(destination, image, nil)
                    #expect(CGImageDestinationFinalize(destination))
                }
            }
        }
    }

    /// Vertical stripes 24 pixels wide in five colors, so any column drawn twice shows.
    static func stripedFrame(width: Int, height: Int) -> CVPixelBuffer? {
        guard let buffer = quadrantFrame(width: width, height: height) else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let colors: [(UInt8, UInt8, UInt8)] = [(230, 40, 40), (250, 250, 250), (40, 80, 230), (20, 20, 20), (250, 200, 0)]
        for y in 0 ..< height {
            let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt8.self)
            for x in 0 ..< width {
                let (r, g, b) = colors[(x / 24) % colors.count]
                row[x * 4] = b; row[x * 4 + 1] = g; row[x * 4 + 2] = r; row[x * 4 + 3] = 255
            }
        }
        return buffer
    }

    private static func target(_ renderer: FoldSceneRenderer, width: Int, height: Int) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: renderer.pixelFormat, width: width, height: height, mipmapped: false
        )
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        return renderer.metalDevice.makeTexture(descriptor: descriptor)
    }

    static func quadrantFrame(width: Int, height: Int) -> CVPixelBuffer? {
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
