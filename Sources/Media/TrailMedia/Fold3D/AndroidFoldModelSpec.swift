import Foundation

/// What the rigid Android fold model is built from, all of it official: the AOSP device skin of
/// the AVD (art and layout, Apache-2.0, `platform/tools/adt/idea`
/// `artwork/resources/device-art-resources/<skin>/{closed,default}/`), the emulator's display
/// and hinge (`hw.lcd.*`, `hw.displayRegion.0.1.*`, `hw.sensor.hinge.areas`) and the public
/// spec sheet for what the skin cannot tell (height and thickness). Nothing is drawn by hand:
/// the face, bezel, corners and camera hole are the skin's. What the skin does not carry (the
/// body's colorways and the rear camera island) is measured on Google's product photos.
public struct AndroidFoldModelSpec: Hashable, Sendable {
    /// One face's skin: the art, its size and where the display sits in it, in art pixels.
    public struct Face: Hashable, Sendable {
        /// Relative to the skin folder.
        public var art: String
        public var artWidth: Double
        public var artHeight: Double
        public var screenX: Double
        public var screenY: Double
        public var screenWidth: Double
        public var screenHeight: Double
        /// Width of the aluminium rim drawn at the art's free edges, in art pixels: the 3D rim
        /// takes it, the glass starts inside it.
        public var rimWidth: Double
        /// The display hole's corner radius as the art draws it, in art pixels (measured on the
        /// art: where its top edge stops being clear).
        public var holeCornerRadius: Double

        public init(
            art: String,
            artWidth: Double,
            artHeight: Double,
            screenX: Double,
            screenY: Double,
            screenWidth: Double,
            screenHeight: Double,
            rimWidth: Double,
            holeCornerRadius: Double
        ) {
            self.art = art
            self.artWidth = artWidth
            self.artHeight = artHeight
            self.screenX = screenX
            self.screenY = screenY
            self.screenWidth = screenWidth
            self.screenHeight = screenHeight
            self.rimWidth = rimWidth
            self.holeCornerRadius = holeCornerRadius
        }
    }

    /// The body's finish: one color for the rim, the back glass and the camera island (screens and
    /// bezels stay black), as the real device's colorways. sRGB, sampled from Google's product
    /// photos of each colorway.
    public struct Finish: Hashable, Sendable {
        public var name: String
        public var body: SIMD3<Double>
        /// How much of the body color the surfaces give off on their own (emissive intensity):
        /// the mirror's scene light, tuned for the iPhone Duo, renders a white body mid grey
        /// (tone mapping), so a light finish needs it to read as the photo's off-white.
        public var glow: Double

        public init(name: String, body: SIMD3<Double>, glow: Double = 0) {
            self.name = name
            self.body = body
            self.glow = glow
        }
    }

    /// The rear camera island on the back of the half without the cover: a raised block with the
    /// two stacked lens bars, the lenses, the flash and the microphone on its top face.
    /// Millimetres: the block from the half's outer edge and top, everything on it from the
    /// block's outer edge and top (seen from the back, the outer edge is on the left).
    public struct CameraModule: Hashable, Sendable {
        /// A shape on the block's face: a lens bar, a lens, the flash or the microphone.
        public struct Cutout: Hashable, Sendable {
            public var fromOuterEdge: Double
            public var fromTop: Double
            public var width: Double
            public var height: Double
            public var cornerRadius: Double

            public init(fromOuterEdge: Double, fromTop: Double, width: Double, height: Double, cornerRadius: Double) {
                self.fromOuterEdge = fromOuterEdge
                self.fromTop = fromTop
                self.width = width
                self.height = height
                self.cornerRadius = cornerRadius
            }

            /// A round one, by its center and diameter.
            public static func circle(centerFromOuterEdge x: Double, centerFromTop y: Double, diameter: Double) -> Cutout {
                Cutout(
                    fromOuterEdge: x - diameter / 2, fromTop: y - diameter / 2,
                    width: diameter, height: diameter, cornerRadius: diameter / 2
                )
            }
        }

        public var fromOuterEdge: Double
        public var fromTop: Double
        public var width: Double
        public var height: Double
        public var cornerRadius: Double
        public var protrusion: Double
        /// The two stacked lens bars (pills), black.
        public var lensBars: [Cutout]
        /// The lenses inside the bars, a shade lighter than the bars.
        public var lenses: [Cutout]
        /// The flash, a warm white disc.
        public var flash: Cutout
        /// The microphone hole, black.
        public var microphone: Cutout

        public init(
            fromOuterEdge: Double,
            fromTop: Double,
            width: Double,
            height: Double,
            cornerRadius: Double,
            protrusion: Double,
            lensBars: [Cutout] = [],
            lenses: [Cutout] = [],
            flash: Cutout,
            microphone: Cutout
        ) {
            self.fromOuterEdge = fromOuterEdge
            self.fromTop = fromTop
            self.width = width
            self.height = height
            self.cornerRadius = cornerRadius
            self.protrusion = protrusion
            self.lensBars = lensBars
            self.lenses = lenses
            self.flash = flash
            self.microphone = microphone
        }
    }

    /// The device this spec builds.
    public var device: FoldDeviceModel
    /// The skin folder's name under `$ANDROID_HOME/skins/` (as the AVD's `skin.name`).
    public var skinName: String
    /// The cover display's face (`closed/`): the hinge is on its left.
    public var cover: Face
    /// The open device's face (`default/`), both halves, the hinge vertical.
    public var inner: Face
    /// The physical fold in inner display pixels from its left: where the body folds, so both
    /// halves are as wide as the device really is. The AVD's `hw.sensor.hinge.areas` is the
    /// Emulator's logical hinge and need not be the body's middle (the Pixel Fold's says 1080 of
    /// 2208, which would make the back half 3.7 mm wider than the cover).
    public var innerHingeX: Double
    /// The device's height (public spec); both faces' art are scaled to it.
    public var heightMillimetres: Double
    /// Each half's thickness open (public spec).
    public var halfThicknessMillimetres: Double
    /// The gap between the halves closed (public spec: folded thickness − two halves).
    public var closedGapMillimetres: Double
    /// The body's outer corner radius, in inner art pixels: concentric with the inner display — its
    /// corner radius plus the bezel to the body edge — as on the real device. The AOSP art draws the
    /// outer corner a little rounder than concentric (182 vs ~163 px measured), and a single slab
    /// carries both faces, so the radius is derived here instead of copied from the art.
    public var outerCornerRadius: Double { inner.holeCornerRadius + inner.screenX }
    /// The hinge spine's width on the cover face, in cover art pixels (the band the art draws
    /// at its hinge edge).
    public var spineWidth: Double
    public var camera: CameraModule
    /// The finish on a dark Mac (`FoldShellColor.dark`).
    public var darkFinish: Finish
    /// The finish on a light Mac (`FoldShellColor.light`).
    public var lightFinish: Finish

    /// The finish the Mac's appearance picks, as the iPhone Duo's `Dark`/`Light` variants.
    public func finish(_ shell: FoldShellColor) -> Finish {
        shell == .dark ? darkFinish : lightFinish
    }

    public init(
        device: FoldDeviceModel,
        skinName: String,
        cover: Face,
        inner: Face,
        innerHingeX: Double,
        heightMillimetres: Double,
        halfThicknessMillimetres: Double,
        closedGapMillimetres: Double,
        spineWidth: Double,
        camera: CameraModule,
        darkFinish: Finish,
        lightFinish: Finish
    ) {
        self.device = device
        self.skinName = skinName
        self.cover = cover
        self.inner = inner
        self.innerHingeX = innerHingeX
        self.heightMillimetres = heightMillimetres
        self.halfThicknessMillimetres = halfThicknessMillimetres
        self.closedGapMillimetres = closedGapMillimetres
        self.spineWidth = spineWidth
        self.camera = camera
        self.darkFinish = darkFinish
        self.lightFinish = lightFinish
    }

    /// Pixel 9 Pro Fold: skin `pixel_9_pro_fold` (layouts: closed 1236×2554, display 1080×2424
    /// at 94,70; default 2204×2274, display 2076×2152 at 62,62), AVD hinge at x = 1038 of the
    /// inner display, spec sheet 155.2 mm tall, 5.1 mm per half open, 10.5 mm folded.
    public static let pixel9ProFold = AndroidFoldModelSpec(
        device: .pixel9ProFold,
        skinName: "pixel_9_pro_fold",
        cover: Face(
            art: "closed/back.webp",
            artWidth: 1236,
            artHeight: 2554,
            screenX: 94,
            screenY: 70,
            screenWidth: 1080,
            screenHeight: 2424,
            rimWidth: 25,
            holeCornerRadius: 149
        ),
        inner: Face(
            art: "default/back.webp",
            artWidth: 2204,
            artHeight: 2274,
            screenX: 62,
            screenY: 62,
            screenWidth: 2076,
            screenHeight: 2152,
            rimWidth: 14,
            holeCornerRadius: 112
        ),
        innerHingeX: 1038,
        heightMillimetres: 155.2,
        halfThicknessMillimetres: 5.1,
        closedGapMillimetres: 0.3,
        spineWidth: 52,
        // Measured on the Porcelain product photo, scaled by the real 155.2 mm height (4.50 px/mm).
        camera: CameraModule(
            fromOuterEdge: 3.8,
            fromTop: 4.0,
            width: 47,
            height: 35,
            cornerRadius: 6.5,
            protrusion: 1.6,
            lensBars: [
                .init(fromOuterEdge: 2.9, fromTop: 2.4, width: 27.7, height: 14.6, cornerRadius: 6.4),
                .init(fromOuterEdge: 2.9, fromTop: 18.4, width: 27.7, height: 14.6, cornerRadius: 6.4),
            ],
            lenses: [
                .circle(centerFromOuterEdge: 22.6, centerFromTop: 9.7, diameter: 6.0),
                .circle(centerFromOuterEdge: 11.0, centerFromTop: 25.7, diameter: 6.0),
                .circle(centerFromOuterEdge: 23.6, centerFromTop: 25.7, diameter: 6.0),
            ],
            flash: .circle(centerFromOuterEdge: 38.0, centerFromTop: 9.6, diameter: 5.0),
            microphone: .circle(centerFromOuterEdge: 38.2, centerFromTop: 25.8, diameter: 1.0)
        ),
        // Sampled from the product photos: Obsidian's back reads (47, 47, 47) to (50, 50, 50),
        // Porcelain's back, rim and island (236, 229, 225), (219, 209, 199), (227, 214, 204).
        darkFinish: Finish(name: "Obsidian", body: SIMD3(48, 48, 49) / 255),
        lightFinish: Finish(name: "Porcelain", body: SIMD3(233, 225, 215) / 255, glow: 0.55)
    )

    /// Pixel Fold (2023): skin `pixel_fold` (layouts: closed 1268×2233, display 1080×2092 at
    /// 116,73; default 2368×2087, display 2208×1840 at 77,126), fold at x = 1104, the middle of the
    /// inner display (the AVD's `hw.sensor.hinge.areas=1080-0-0-1840` is a zero-width logical
    /// hinge, not the body's fold: with it the halves were 77.4 and 81.1 mm against the 79.3 mm
    /// cover, the back sticking out past the front folded), spec sheet 139.7 mm tall, 5.8 mm per half
    /// open, 12.1 mm folded. Rim, hole radius and spine measured on the art the same way as the
    /// Pixel 9 Pro Fold's (which gives back its 25/14, 149/112 and 52).
    public static let pixelFold = AndroidFoldModelSpec(
        device: .pixelFold,
        skinName: "pixel_fold",
        cover: Face(
            art: "closed/back.webp",
            artWidth: 1268,
            artHeight: 2233,
            screenX: 116,
            screenY: 73,
            screenWidth: 1080,
            screenHeight: 2092,
            rimWidth: 28,
            holeCornerRadius: 81
        ),
        inner: Face(
            art: "default/back.webp",
            artWidth: 2368,
            artHeight: 2087,
            screenX: 77,
            screenY: 126,
            screenWidth: 2208,
            screenHeight: 1840,
            rimWidth: 22,
            holeCornerRadius: 40
        ),
        innerHingeX: 1104,
        heightMillimetres: 139.7,
        halfThicknessMillimetres: 5.8,
        closedGapMillimetres: 0.5,
        spineWidth: 78,
        // The camera visor, measured on the Porcelain back drawing scaled by the real 139.7 mm
        // height (16.1 px/mm): a bar across the back with the two-lens pill, the telephoto disc,
        // the flash and the microphone. Protrusion: 8.3 mm at the bar against 5.7 mm body (launch
        // coverage, unverified), rounded down.
        camera: CameraModule(
            fromOuterEdge: 4.6,
            fromTop: 12.0,
            width: 65.2,
            height: 20.2,
            cornerRadius: 4.4,
            protrusion: 2.4,
            lensBars: [
                .init(fromOuterEdge: 10.1, fromTop: 5.1, width: 27.0, height: 10.1, cornerRadius: 5.05),
                .circle(centerFromOuterEdge: 44.6, centerFromTop: 10.1, diameter: 11.9),
            ],
            lenses: [
                .circle(centerFromOuterEdge: 16.0, centerFromTop: 10.1, diameter: 5.0),
                .circle(centerFromOuterEdge: 31.0, centerFromTop: 10.1, diameter: 5.0),
                .circle(centerFromOuterEdge: 44.6, centerFromTop: 10.1, diameter: 5.0),
            ],
            flash: .circle(centerFromOuterEdge: 6.6, centerFromTop: 6.6, diameter: 4.1),
            microphone: .circle(centerFromOuterEdge: 6.6, centerFromTop: 13.5, diameter: 1.0)
        ),
        // Google's colorways: Obsidian as the Pixel 9 Pro Fold's (photos); Porcelain's back and
        // rim read (227, 219, 210) and (233, 226, 218) on the drawing.
        darkFinish: Finish(name: "Obsidian", body: SIMD3(48, 48, 49) / 255),
        lightFinish: Finish(name: "Porcelain", body: SIMD3(230, 222, 214) / 255, glow: 0.55)
    )

    /// Pixel 10 Pro Fold (2025): skin `pixel_10_pro_fold` (display 1080×2364 at 84,66 closed,
    /// 2076×2152 at 62,58 open). Its layouts repeat the Pixel 9 Pro Fold's sizes (1236×2554,
    /// 2204×2274), but its images are 1236×2495 and 2201×2268: the faces are the images, as the
    /// Emulator draws them (bezels 66/65 above and below the cover). Fold at x = 1038, the
    /// middle of the inner display; spec sheet 155.2 mm tall, 5.2 mm per half open, 10.8 mm folded.
    /// Its art is drawn like the Pixel 9 Pro Fold's (same sizes and style), so rim, hole radius and
    /// spine are measured against it on the same rows: rim 29/15, hole 137/125, spine 41 (the
    /// Pixel 9 Pro Fold's 25/14, 149/112, 52).
    public static let pixel10ProFold = AndroidFoldModelSpec(
        device: .pixel10ProFold,
        skinName: "pixel_10_pro_fold",
        cover: Face(
            art: "closed/back.webp",
            artWidth: 1236,
            artHeight: 2495,
            screenX: 84,
            screenY: 66,
            screenWidth: 1080,
            screenHeight: 2364,
            rimWidth: 29,
            holeCornerRadius: 137
        ),
        inner: Face(
            art: "default/back.webp",
            artWidth: 2201,
            artHeight: 2268,
            screenX: 62,
            screenY: 58,
            screenWidth: 2076,
            screenHeight: 2152,
            rimWidth: 15,
            holeCornerRadius: 125
        ),
        innerHingeX: 1038,
        heightMillimetres: 155.2,
        halfThicknessMillimetres: 5.2,
        closedGapMillimetres: 0.4,
        spineWidth: 41,
        // Measured on Google Store's Moonstone back view (the closed device, 820 px for its
        // 155.2 mm: 5.28 px/mm; only measurements taken): the island, its two lens bars, the
        // telephoto lens in the top bar, the main and ultrawide in the bottom one, flash and
        // microphone. Protrusion as the Pixel 9 Pro Fold's (not visible from the back).
        camera: CameraModule(
            fromOuterEdge: 4.9,
            fromTop: 4.0,
            width: 47.7,
            height: 35.6,
            cornerRadius: 6.5,
            protrusion: 1.6,
            lensBars: [
                .init(fromOuterEdge: 2.65, fromTop: 2.65, width: 30.6, height: 14.4, cornerRadius: 6.4),
                .init(fromOuterEdge: 2.65, fromTop: 18.5, width: 30.6, height: 14.6, cornerRadius: 6.4),
            ],
            lenses: [
                .circle(centerFromOuterEdge: 25.7, centerFromTop: 9.8, diameter: 5.7),
                .circle(centerFromOuterEdge: 10.2, centerFromTop: 25.9, diameter: 4.2),
                .circle(centerFromOuterEdge: 25.7, centerFromTop: 25.6, diameter: 6.0),
            ],
            flash: .circle(centerFromOuterEdge: 40.5, centerFromTop: 9.8, diameter: 5.5),
            microphone: .circle(centerFromOuterEdge: 40.3, centerFromTop: 25.5, diameter: 1.0)
        ),
        // Google Store photos: Moonstone's back reads (109, 116, 132); Jade's back is not shown,
        // its rim (the same finish) reads (216, 214, 191).
        darkFinish: Finish(name: "Moonstone", body: SIMD3(109, 116, 132) / 255),
        lightFinish: Finish(name: "Jade", body: SIMD3(216, 214, 191) / 255, glow: 0.55)
    )

    /// The SDK roots to look in, in order: `ANDROID_HOME`, `ANDROID_SDK_ROOT`, then the
    /// Android Studio default.
    public static func sdkRoots(environment: [String: String] = ProcessInfo.processInfo.environment) -> [URL] {
        var roots: [URL] = []
        for key in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] {
            if let value = environment[key], !value.isEmpty { roots.append(URL(fileURLWithPath: value)) }
        }
        #if os(macOS)
        roots.append(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Android/sdk"))
        #endif
        // iPhone and iPad have no Android SDK: the Pixel Fold's model is built on the Mac only.
        return roots
    }

    /// The skin folder holding both faces' art: `TRAIL_ANDROID_FOLD_SKIN` names one directly (a
    /// folder named after this spec's skin); else
    /// the SDK's (`$ANDROID_HOME/skins/<skin>`); else the art Trail downloaded from AOSP for the
    /// mirror (`<data>/device-art/<commit>/<skin>`, roots from `AndroidFoldArt.register`).
    public func locateSkin(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        downloadedArtRoots: [URL] = AndroidFoldArt.registeredRoots
    ) -> URL? {
        var candidates: [URL] = []
        // The override names one skin folder: it stands only for the spec of that skin, so another
        // fold never draws its art with this spec's measurements. The folds' art shares its file
        // names, so the folder's name is what tells them apart; a mismatch is said at notice level.
        if let override = environment["TRAIL_ANDROID_FOLD_SKIN"], !override.isEmpty {
            let url = URL(fileURLWithPath: override)
            if url.standardizedFileURL.lastPathComponent == skinName {
                candidates.append(url)
            } else {
                MediaLog.render.notice(
                    "TRAIL_ANDROID_FOLD_SKIN ignored for this fold: its folder must be named after the skin skin=\(skinName, privacy: .private) override=\(override, privacy: .private)"
                )
            }
        }
        candidates += Self.sdkRoots(environment: environment).map {
            $0.appendingPathComponent("skins", isDirectory: true).appendingPathComponent(skinName, isDirectory: true)
        }
        candidates += downloadedArtRoots.flatMap { AndroidFoldArt.downloadedSkins(named: skinName, in: $0) }
        for candidate in candidates where hasArt(in: candidate) {
            return candidate
        }
        MediaLog.render.debug(
            "Android fold skin not found skin=\(skinName, privacy: .private) candidates=\(candidates.map(\.path).joined(separator: ","), privacy: .private)"
        )
        return nil
    }

    private func hasArt(in directory: URL) -> Bool {
        [cover.art, inner.art].allSatisfy {
            FileManager.default.isReadableFile(atPath: directory.appendingPathComponent($0).path)
        }
    }
}

/// Where this process's Trail keeps the Android device art it downloaded from AOSP
/// (`<data>/device-art`, one folder per pinned commit). The Desktop and the daemon register their
/// data folder once at launch; the fold models then find a Pixel Fold's art there when the SDK
/// has no skin for it.
public enum AndroidFoldArt {
    private final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var roots: [URL] = []

        func add(_ root: URL) {
            lock.lock()
            defer { lock.unlock() }
            if !roots.contains(root) { roots.append(root) }
        }

        var all: [URL] {
            lock.lock()
            defer { lock.unlock() }
            return roots
        }
    }

    private static let registry = Registry()

    /// Registers `<dataDirectory>/device-art`.
    public static func register(dataDirectory: URL) {
        registry.add(dataDirectory.appendingPathComponent("device-art", isDirectory: true).standardizedFileURL)
    }

    public static var registeredRoots: [URL] { registry.all }

    /// `<root>/<commit>/<skin>` for every pinned commit downloaded, most recently written first.
    /// Each commit folder holds only complete devices, so any of them is whole art; the one
    /// written last is the one the daemon of this build downloaded (a new pin downloads anew).
    static func downloadedSkins(named skin: String, in root: URL) -> [URL] {
        let commits: [URL]
        do {
            commits = try FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            MediaLog.render.debug("No downloaded device art root=\(root.path, privacy: .private) error=\(error: error)")
            return []
        }
        // The skin folder's own date: a commit folder's changes whenever any device lands in it.
        let dated = commits.map { commit -> (URL, Date) in
            let folder = commit.appendingPathComponent(skin, isDirectory: true)
            do {
                let date = try folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                return (folder, date ?? .distantPast)
            } catch {
                MediaLog.render.debug("No downloaded art for skin path=\(folder.path, privacy: .private) error=\(error: error)")
                return (folder, .distantPast)
            }
        }
        return dated.sorted { $0.1 > $1.1 }.map(\.0)
    }
}
