import Foundation
import Testing
import TrailRuntime

@testable import TrailAndroidEmulator
@testable import TrailAndroidShared

@Suite("Android AVD device-frame resolver")
struct AndroidDeviceFrameResolverTests {
    @Test("Resolves portrait AVD skin geometry, real underlay and occlusion mask")
    func resolvesPortraitSkin() async throws {
        let fixture = FrameFixture.make(
            maskSize: (width: 1_440, height: 3_120),
            cornerRadius: 87
        )
        let fileSystem = FrameFixtureFileSystem(files: fixture.files)
        let resolver = AndroidAVDDeviceFrameResolver(
            avdDirectory: fixture.avdDirectory,
            fileSystem: fileSystem
        )

        let frame = try #require(await resolver.resolveDeviceFrame(
            forAVDName: fixture.avdName,
            screenGeometry: try Self.screenGeometry(scale: 1)
        ))
        let expectedFrameSize = try ScreenPixelSize(width: 1_527, height: 3_289)
        let expectedDisplayRect = try ScreenRect(x: 41, y: 72, width: 1_440, height: 3_120)
        let expectedRadii = try DeviceFrameCornerRadii(
            topLeft: 87,
            topRight: 87,
            bottomRight: 87,
            bottomLeft: 87
        )
        let expectedMaskSize = try ScreenPixelSize(width: 1_440, height: 3_120)
        let expectedFullFrameRect = try Self.fullFrameRect()

        #expect(frame.frameSize == expectedFrameSize)
        #expect(frame.displayRect == expectedDisplayRect)
        #expect(frame.cornerRadii == expectedRadii)
        #expect(frame.sourceRevision.hasPrefix("android-avd-skin-"))
        #expect(!frame.sourceRevision.contains("/"))
        #expect(frame.layers.count == 2)

        let underlay = try #require(frame.layers.first)
        #expect(underlay.role == .shellUnderlay)
        #expect(underlay.maskPolarity == nil)
        #expect(underlay.pixelSize == expectedFrameSize)
        #expect(underlay.destinationRect == expectedFullFrameRect)

        let mask = try #require(frame.layers.last)
        #expect(mask.role == .displayMask)
        // The skin's opaque pixels are a camera/corner OCCLUSION, never a visible-alpha mask.
        #expect(mask.maskPolarity == .occludedAlpha)
        #expect(mask.pixelSize == expectedMaskSize)
        #expect(mask.destinationRect == frame.displayRect)
    }

    @Test("A relative skin.path resolves against the SDK, as the Emulator does", arguments: [
        "skins/pixel_6_pro",
        "pixel_6_pro",
    ])
    func resolvesRelativeSkinPathAgainstSDK(skinPath: String) async throws {
        let fixture = FrameFixture.make(maskSize: (width: 1_440, height: 3_120))
        var files = fixture.files
        files[fixture.configURL.path] = Data("AvdId=Pixel_6_Pro\nskin.path=\(skinPath)\n".utf8)
        let resolver = AndroidAVDDeviceFrameResolver(
            avdDirectory: fixture.avdDirectory,
            sdkRoots: [URL(fileURLWithPath: "/virtual/sdk", isDirectory: true)],
            fileSystem: FrameFixtureFileSystem(files: files)
        )

        let frame = await resolver.resolveDeviceFrame(
            forAVDName: fixture.avdName,
            screenGeometry: try Self.screenGeometry(scale: 1)
        )
        #expect(frame != nil)
    }

    @Test("Full-frame skin mask retains its full-frame destination")
    func keepsFullFrameMaskCoordinates() async throws {
        let fixture = FrameFixture.make(maskSize: (width: 1_527, height: 3_289))
        let resolver = AndroidAVDDeviceFrameResolver(
            avdDirectory: fixture.avdDirectory,
            fileSystem: FrameFixtureFileSystem(files: fixture.files)
        )

        let frame = try #require(await resolver.resolveDeviceFrame(
            forAVDName: fixture.avdName,
            screenGeometry: try Self.screenGeometry(scale: 1)
        ))
        let mask = try #require(frame.layers.last)
        let expectedFullFrameRect = try Self.fullFrameRect()

        #expect(mask.role == .displayMask)
        #expect(mask.maskPolarity == .occludedAlpha)
        #expect(mask.destinationRect == expectedFullFrameRect)
    }

    @Test("Selects the native landscape layout and artwork when the skin declares it")
    func selectsLandscapeVariant() async throws {
        let fixture = FrameFixture.make(
            maskSize: (width: 1_440, height: 3_120),
            includeLandscape: true
        )
        let resolver = AndroidAVDDeviceFrameResolver(
            avdDirectory: fixture.avdDirectory,
            fileSystem: FrameFixtureFileSystem(files: fixture.files)
        )

        let portrait = try #require(await resolver.resolveDeviceFrame(
            forAVDName: fixture.avdName,
            screenGeometry: try Self.screenGeometry(scale: 1)
        ))
        let landscapeGeometry = try Self.landscapeScreenGeometry()
        let landscape = try #require(await resolver.resolveDeviceFrame(
            forAVDName: fixture.avdName,
            screenGeometry: landscapeGeometry
        ))
        let expectedLandscapeFrameSize = try ScreenPixelSize(width: 3_289, height: 1_527)
        let expectedLandscapeDisplay = try ScreenRect(x: 72, y: 41, width: 3_120, height: 1_440)
        let expectedLandscapeFrameRect = try Self.landscapeFrameRect()

        #expect(landscape.screenGeometry == landscapeGeometry)
        #expect(landscape.frameSize == expectedLandscapeFrameSize)
        #expect(landscape.displayRect == expectedLandscapeDisplay)
        #expect(landscape.layers.count == 2)
        #expect(landscape.layers[0].role == .shellUnderlay)
        #expect(landscape.layers[0].pixelSize == expectedLandscapeFrameSize)
        #expect(landscape.layers[0].destinationRect == expectedLandscapeFrameRect)
        #expect(landscape.layers[1].role == .displayMask)
        #expect(landscape.layers[1].maskPolarity == .occludedAlpha)
        #expect(landscape.layers[1].destinationRect == expectedLandscapeDisplay)
        #expect(landscape.sourceRevision != portrait.sourceRevision)
    }

    @Test("Landscape remains unavailable when the AVD has no native landscape variant")
    func missingLandscapeVariantIsUnavailable() async throws {
        let fixture = FrameFixture.make(maskSize: (width: 1_440, height: 3_120))
        let resolver = AndroidAVDDeviceFrameResolver(
            avdDirectory: fixture.avdDirectory,
            fileSystem: FrameFixtureFileSystem(files: fixture.files)
        )

        let frame = await resolver.resolveDeviceFrame(
            forAVDName: fixture.avdName,
            screenGeometry: try Self.landscapeScreenGeometry()
        )

        #expect(frame == nil)
    }

    @Test("Memoizes read-only skin assets while rebinding the current authenticated geometry")
    func memoizesSkinAndRebindsGeometry() async throws {
        let fixture = FrameFixture.make(maskSize: (width: 1_440, height: 3_120))
        let fileSystem = FrameFixtureFileSystem(files: fixture.files)
        let resolver = AndroidAVDDeviceFrameResolver(
            avdDirectory: fixture.avdDirectory,
            fileSystem: fileSystem
        )
        let initial = try Self.screenGeometry(scale: 1)
        let current = try Self.screenGeometry(scale: 2)

        let first = try #require(await resolver.resolveDeviceFrame(
            forAVDName: fixture.avdName,
            screenGeometry: initial
        ))
        let second = try #require(await resolver.resolveDeviceFrame(
            forAVDName: fixture.avdName,
            screenGeometry: current
        ))

        #expect(first.screenGeometry == initial)
        #expect(second.screenGeometry == current)
        #expect(first.sourceRevision == second.sourceRevision)
        // The AVD's <name>.ini (absent here), config.ini, layout, artwork, mask.
        #expect(await fileSystem.readCount == 5)
    }

    @Test("Connection resolves frame with current Runner geometry without opening a stream")
    func connectionUsesAuthenticatedRunnerGeometry() async throws {
        let fixture = FrameFixture.make(maskSize: (width: 1_440, height: 3_120))
        let fileSystem = FrameFixtureFileSystem(files: fixture.files)
        let resolver = AndroidAVDDeviceFrameResolver(
            avdDirectory: fixture.avdDirectory,
            fileSystem: fileSystem
        )
        let geometry = try Self.screenGeometry(scale: 1)
        let raw = FrameRawConnection(geometry: geometry)
        let connection = try Self.connection(
            raw: raw,
            resolver: resolver,
            avdName: fixture.avdName
        )

        let frame = try #require(await connection.resolveDeviceFrame())

        #expect(frame.screenGeometry == geometry)
        #expect(await raw.geometryReadCount == 1)
        // The AVD's <name>.ini (absent here), config.ini, layout, artwork, mask.
        #expect(await fileSystem.readCount == 5)
    }

    @Test("Malformed layouts are an unavailable frame, never an invented shell")
    func malformedLayoutIsUnavailable() async throws {
        let fixture = FrameFixture.make(maskSize: (width: 1_440, height: 3_120))
        var malformed = fixture.files
        malformed[fixture.layoutURL.path] = Data("parts { device { display { width nope } } }".utf8)
        let events = FrameDebugEvents()
        let resolver = AndroidAVDDeviceFrameResolver(
            avdDirectory: fixture.avdDirectory,
            fileSystem: FrameFixtureFileSystem(files: malformed),
            debugLog: { event, context in
                Task { await events.record(event: event, context: context) }
            }
        )

        let frame = await resolver.resolveDeviceFrame(
            forAVDName: fixture.avdName,
            screenGeometry: try Self.screenGeometry(scale: 1)
        )

        #expect(frame == nil)
        await Task.yield()
        #expect(await events.events.contains(where: { $0.event == "android_device_frame_unavailable" }))
    }

    @Test("A stopped AVD's configured panel yields its portrait shell without a Session")
    func naturalGeometryFromConfig() async throws {
        let base = FrameFixture.make(maskSize: (width: 1_440, height: 3_120))
        var files = base.files
        let config = String(decoding: try #require(files[base.configURL.path]), as: UTF8.self)
        files[base.configURL.path] = Data("""
        \(config)
        hw.lcd.width=1080
        hw.lcd.height=2340
        hw.lcd.density=480
        """.utf8)
        let resolver = AndroidAVDDeviceFrameResolver(
            avdDirectory: base.avdDirectory,
            fileSystem: FrameFixtureFileSystem(files: files)
        )

        let geometry = try #require(await resolver.naturalScreenGeometry(forAVDName: base.avdName))
        #expect(geometry.pixelSize == (try ScreenPixelSize(width: 1_080, height: 2_340)))
        #expect(geometry.scale == 3)
        #expect(geometry.orientation == .portrait)
        #expect(geometry.viewportInScreenPoints.width == 360)

        let frame = try #require(await resolver.resolveDeviceFrame(
            forAVDName: base.avdName,
            screenGeometry: geometry
        ))
        #expect(frame.screenGeometry == geometry)
    }

    @Test("A stopped Pixel Tablet keeps its landscape shell: the layout places the art part it names")
    func stoppedTabletLandscapeShell() async throws {
        let avdDirectory = URL(fileURLWithPath: "/virtual/avd", isDirectory: true)
        let skin = URL(fileURLWithPath: "/virtual/sdk/skins/pixel_tablet", isDirectory: true)
        // Android Studio's `pixel_tablet` layout, verbatim: one `landscape` layout placing the
        // art part called `portrait`.
        let layout = """
        parts {
          device {
            display {
              width 2560
              height 1600
              x 0
              y 0
            }
          }
          portrait {
            background {
              image back.webp
            }
            foreground {
              mask mask.webp
            }
          }
        }
        layouts {
          landscape {
            width 2798
            height 1837
            event EV_SW:0:1
            part1 {
              name portrait
              x 0
              y 0
            }
            part2 {
              name device
              x 119
              y 117
            }
          }
        }
        """
        let config = """
        AvdId=Painter_Tablet
        skin.path=/virtual/sdk/skins/pixel_tablet
        hw.initialOrientation=portrait
        hw.lcd.width=2560
        hw.lcd.height=1600
        hw.lcd.density=320
        """
        let files: [String: Data] = [
            avdDirectory.appendingPathComponent("Painter_Tablet.avd/config.ini").path: Data(config.utf8),
            skin.appendingPathComponent("layout").path: Data(layout.utf8),
            skin.appendingPathComponent("back.webp").path: FrameFixture.webP(width: 2_798, height: 1_837),
            skin.appendingPathComponent("mask.webp").path: FrameFixture.webP(width: 2_560, height: 1_600),
        ]
        let resolver = AndroidAVDDeviceFrameResolver(
            avdDirectory: avdDirectory,
            fileSystem: FrameFixtureFileSystem(files: files)
        )

        let geometry = try #require(await resolver.naturalScreenGeometry(forAVDName: "Painter_Tablet"))
        #expect(geometry.pixelSize == (try ScreenPixelSize(width: 2_560, height: 1_600)))
        #expect(geometry.orientation == .landscape)

        let frame = try #require(await resolver.resolveDeviceFrame(
            forAVDName: "Painter_Tablet",
            screenGeometry: geometry
        ))
        #expect(frame.frameSize == (try ScreenPixelSize(width: 2_798, height: 1_837)))
        #expect(frame.displayRect == (try ScreenRect(x: 119, y: 117, width: 2_560, height: 1_600)))
    }

    @Test("A layout that places more parts than its art keeps the art named after it")
    func layoutWithControlsPart() async throws {
        let avdDirectory = URL(fileURLWithPath: "/virtual/avd", isDirectory: true)
        let skin = URL(fileURLWithPath: "/virtual/sdk/skins/old_phone", isDirectory: true)
        let layout = """
        parts {
          device {
            display {
              width 1080
              height 2400
              x 0
              y 0
            }
          }
          portrait {
            background {
              image back.webp
            }
          }
          controls {
            background {
              image controls.webp
            }
          }
        }
        layouts {
          portrait {
            width 1200
            height 2600
            part1 {
              name portrait
              x 0
              y 0
            }
            part2 {
              name device
              x 60
              y 100
            }
            part3 {
              name controls
              x 0
              y 2500
            }
          }
        }
        """
        let config = """
        AvdId=Old_Phone
        skin.path=/virtual/sdk/skins/old_phone
        hw.lcd.width=1080
        hw.lcd.height=2400
        hw.lcd.density=420
        """
        let files: [String: Data] = [
            avdDirectory.appendingPathComponent("Old_Phone.avd/config.ini").path: Data(config.utf8),
            skin.appendingPathComponent("layout").path: Data(layout.utf8),
            skin.appendingPathComponent("back.webp").path: FrameFixture.webP(width: 1_200, height: 2_600),
        ]
        let resolver = AndroidAVDDeviceFrameResolver(
            avdDirectory: avdDirectory,
            fileSystem: FrameFixtureFileSystem(files: files)
        )
        let geometry = try #require(await resolver.naturalScreenGeometry(forAVDName: "Old_Phone"))
        let frame = try #require(await resolver.resolveDeviceFrame(
            forAVDName: "Old_Phone",
            screenGeometry: geometry
        ))
        #expect(frame.frameSize == (try ScreenPixelSize(width: 1_200, height: 2_600)))
    }

    @Test("A stopped foldable takes the posture its AVD boots in, so it keeps a frame")
    func stoppedFoldableBootPosture() async throws {
        let base = FrameFixture.make(maskSize: (width: 1_440, height: 3_120))
        var files = base.files
        let config = String(decoding: try #require(files[base.configURL.path]), as: UTF8.self)
        func geometry(defaults: String) async throws -> ScreenGeometry {
            files[base.configURL.path] = Data("""
            \(config)
            hw.lcd.width=2208
            hw.lcd.height=1840
            hw.lcd.density=420
            hw.displayRegion.0.1.width=1080
            hw.displayRegion.0.1.height=2092
            hw.sensor.hinge=yes
            hw.sensor.hinge.defaults=\(defaults)
            hw.sensor.hinge_angles_posture_definitions=0-30, 30-150, 150-180
            """.utf8)
            let resolver = AndroidAVDDeviceFrameResolver(
                avdDirectory: base.avdDirectory,
                fileSystem: FrameFixtureFileSystem(files: files)
            )
            return try #require(await resolver.naturalScreenGeometry(forAVDName: base.avdName))
        }
        // 180, as every Pixel fold's AVD declares: open, the inner panel as the Emulator lays it out.
        let open = try await geometry(defaults: "180")
        #expect(open.display?.posture == .unfolded)
        #expect(open.pixelSize == (try ScreenPixelSize(width: 2_208, height: 1_840)))
        // Closed: the cover panel.
        let closed = try await geometry(defaults: "0")
        #expect(closed.display?.posture == .folded)
        #expect(closed.pixelSize == (try ScreenPixelSize(width: 1_080, height: 2_092)))
    }

    @Test("An AVD without a configured panel has no Session-less shell")
    func missingPanelHasNoNaturalGeometry() async {
        let base = FrameFixture.make(maskSize: (width: 1_440, height: 3_120))
        let resolver = AndroidAVDDeviceFrameResolver(
            avdDirectory: base.avdDirectory,
            fileSystem: FrameFixtureFileSystem(files: base.files)
        )

        #expect(await resolver.naturalScreenGeometry(forAVDName: base.avdName) == nil)
    }

    @Test("A foldable skin resolves the cover frame when folded and the inner frame when open")
    func resolvesFoldableSkinPerPosture() async throws {
        let fixture = FoldFixture.make()
        let resolver = AndroidAVDDeviceFrameResolver(
            avdDirectory: fixture.avdDirectory,
            fileSystem: FrameFixtureFileSystem(files: fixture.files)
        )

        let folded = try #require(await resolver.resolveDeviceFrame(
            forAVDName: fixture.avdName,
            screenGeometry: try Self.foldGeometry(width: 1_080, height: 2_424, posture: .folded)
        ))
        #expect(folded.frameSize == (try ScreenPixelSize(width: 1_236, height: 2_554)))
        #expect(folded.displayRect == (try ScreenRect(x: 94, y: 70, width: 1_080, height: 2_424)))
        #expect(folded.cornerRadii == (try DeviceFrameCornerRadii(
            topLeft: 75, topRight: 75, bottomRight: 75, bottomLeft: 75
        )))
        #expect(folded.layers.count == 2)
        #expect(folded.layers[0].pixelSize == folded.frameSize)
        #expect(folded.layers[1].role == .displayMask)
        #expect(folded.layers[1].destinationRect == folded.displayRect)

        // The inner panel is a `landscape` layout block holding the `portrait` artwork part.
        let unfolded = try #require(await resolver.resolveDeviceFrame(
            forAVDName: fixture.avdName,
            screenGeometry: try Self.foldGeometry(width: 2_076, height: 2_152, posture: .unfolded)
        ))
        #expect(unfolded.frameSize == (try ScreenPixelSize(width: 2_204, height: 2_274)))
        #expect(unfolded.displayRect == (try ScreenRect(x: 62, y: 62, width: 2_076, height: 2_152)))
        #expect(unfolded.layers.count == 2)
        #expect(unfolded.layers[0].pixelSize == unfolded.frameSize)
        #expect(unfolded.layers[1].destinationRect == unfolded.displayRect)
        #expect(unfolded.sourceRevision != folded.sourceRevision)
    }

    @Test("A foldable skin never resolves without a posture")
    func foldableSkinNeedsPosture() async throws {
        let fixture = FoldFixture.make()
        let resolver = AndroidAVDDeviceFrameResolver(
            avdDirectory: fixture.avdDirectory,
            fileSystem: FrameFixtureFileSystem(files: fixture.files)
        )

        let frame = await resolver.resolveDeviceFrame(
            forAVDName: fixture.avdName,
            screenGeometry: try Self.foldGeometry(width: 1_080, height: 2_424, posture: nil)
        )
        #expect(frame == nil)
    }

    @Test("A foldable skin missing the posture's folder has no frame, never a substitute")
    func foldableSkinMissingFolderIsUnavailable() async throws {
        let fixture = FoldFixture.make()
        let withoutInner = fixture.files.filter { !$0.key.contains("/default/") }
        let resolver = AndroidAVDDeviceFrameResolver(
            avdDirectory: fixture.avdDirectory,
            fileSystem: FrameFixtureFileSystem(files: withoutInner)
        )

        let unfolded = await resolver.resolveDeviceFrame(
            forAVDName: fixture.avdName,
            screenGeometry: try Self.foldGeometry(width: 2_076, height: 2_152, posture: .unfolded)
        )
        #expect(unfolded == nil)
        let folded = await resolver.resolveDeviceFrame(
            forAVDName: fixture.avdName,
            screenGeometry: try Self.foldGeometry(width: 1_080, height: 2_424, posture: .folded)
        )
        #expect(folded != nil)
    }

    @Test("A posture folder that declares several layouts is ambiguous and unavailable")
    func ambiguousPostureFolderIsUnavailable() async throws {
        let fixture = FoldFixture.make()
        var files = fixture.files
        let layoutPath = fixture.skinDirectory.appendingPathComponent("default/layout").path
        let layoutData = try #require(files[layoutPath])
        let original = try #require(String(data: layoutData, encoding: .utf8))
        let ambiguous = original.replacingOccurrences(
            of: "  landscape {",
            with: "  portrait {\n    width 1\n    height 1\n  }\n  landscape {"
        )
        files[layoutPath] = Data(ambiguous.utf8)
        let resolver = AndroidAVDDeviceFrameResolver(
            avdDirectory: fixture.avdDirectory,
            fileSystem: FrameFixtureFileSystem(files: files)
        )

        let frame = await resolver.resolveDeviceFrame(
            forAVDName: fixture.avdName,
            screenGeometry: try Self.foldGeometry(width: 2_076, height: 2_152, posture: .unfolded)
        )
        #expect(frame == nil)
    }

    private static func foldGeometry(width: Int, height: Int, posture: DevicePosture?) throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: Double(width), height: Double(height)),
            pixelSize: ScreenPixelSize(width: width, height: height),
            scale: 1,
            display: ScreenDisplay(
                identifier: 0,
                panelCount: posture == nil ? 1 : 2,
                posture: posture,
                nativePixelSize: ScreenPixelSize(width: width, height: height),
                contentRotation: 0
            )
        )
    }

    @Test("An AVD without usable skin lines shows its hardware profile's skin, writing nothing", arguments: [
        "AvdId=Pixel_6_Pro\nhw.device.name=pixel_6_pro\n",
        "AvdId=Pixel_6_Pro\nhw.device.name=pixel_6_pro\nskin.path=/gone/skins/pixel_6_pro\n",
    ])
    func fallsBackToHardwareProfileSkin(config: String) async throws {
        let fixture = FrameFixture.make(maskSize: (width: 1_440, height: 3_120))
        var files = fixture.files
        files[fixture.configURL.path] = Data(config.utf8)
        let resolver = AndroidAVDDeviceFrameResolver(
            avdDirectory: fixture.avdDirectory,
            sdkRoots: [URL(fileURLWithPath: "/virtual/sdk", isDirectory: true)],
            fileSystem: FrameFixtureFileSystem(files: files)
        )

        let frame = try #require(await resolver.resolveDeviceFrame(
            forAVDName: fixture.avdName,
            screenGeometry: try Self.screenGeometry(scale: 1)
        ))
        #expect(frame.frameSize == (try ScreenPixelSize(width: 1_527, height: 3_289)))
    }

    @Test("A profile with no skin on this Mac shows Android Studio's art once downloaded (never awaited), once, into Trail's data folder")
    func downloadsHardwareProfileArtOnDemand() async throws {
        let fixture = FrameFixture.make(maskSize: (width: 1_440, height: 3_120))
        let skinPrefix = fixture.skinDirectory.path + "/"
        let art = Dictionary(uniqueKeysWithValues: fixture.files.compactMap { path, data in
            path.hasPrefix(skinPrefix) ? (String(path.dropFirst(skinPrefix.count)), data) : nil
        })
        let manifest = AndroidDeviceArtManifest(
            commit: "abc123",
            devices: ["pixel_6_pro": art.keys.sorted().map { path in
                .init(
                    path: path,
                    byteCount: art[path]!.count,
                    sha256: AndroidRunnerArtifactDigest.hexDigest(of: art[path]!)
                )
            }]
        )
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("frame-art-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let avdDirectory = root.appendingPathComponent("avd", isDirectory: true)
        let avdRoot = avdDirectory.appendingPathComponent("\(fixture.avdName).avd", isDirectory: true)
        try FileManager.default.createDirectory(at: avdRoot, withIntermediateDirectories: true)
        try Data("AvdId=Pixel_6_Pro\nhw.device.name=pixel_6_pro\n".utf8)
            .write(to: avdRoot.appendingPathComponent("config.ini"))
        let fetcher = StaticArtFetcher(files: art)
        let store = AndroidDeviceArtStore(
            dataDirectory: root.appendingPathComponent("data", isDirectory: true),
            manifest: manifest,
            fetcher: fetcher
        )
        let resolver = AndroidAVDDeviceFrameResolver(
            avdDirectory: avdDirectory,
            sdkRoots: [root.appendingPathComponent("sdk", isDirectory: true)],
            artStore: store
        )

        // The request never waits for the network: it answers without the shell and the art's
        // arrival is announced.
        var landed = store.changes().makeAsyncIterator()
        #expect(await resolver.resolveDeviceFrame(
            forAVDName: fixture.avdName,
            screenGeometry: try Self.screenGeometry(scale: 1)
        ) == nil)
        await landed.next()
        #expect(store.downloadedModels() == ["pixel_6_pro"])
        #expect(await fetcher.requested.count == art.count)

        let frame = try #require(await resolver.resolveDeviceFrame(
            forAVDName: fixture.avdName,
            screenGeometry: try Self.screenGeometry(scale: 1)
        ))
        #expect(frame.frameSize == (try ScreenPixelSize(width: 1_527, height: 3_289)))

        await resolver.invalidateDeviceFrame(forAVDName: fixture.avdName)
        #expect(await resolver.resolveDeviceFrame(
            forAVDName: fixture.avdName,
            screenGeometry: try Self.screenGeometry(scale: 1)
        ) != nil)
        #expect(await fetcher.requested.count == art.count)
    }

    @Test("A download that never answers does not hold the frame request")
    func artDownloadNeverBlocks() async throws {
        let fixture = FrameFixture.make(maskSize: (width: 1_440, height: 3_120))
        let manifest = AndroidDeviceArtManifest(
            commit: "abc123",
            devices: ["pixel_6_pro": [.init(path: "layout", byteCount: 1, sha256: String(repeating: "0", count: 64))]]
        )
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("frame-art-hang-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let avdDirectory = root.appendingPathComponent("avd", isDirectory: true)
        let avdRoot = avdDirectory.appendingPathComponent("\(fixture.avdName).avd", isDirectory: true)
        try FileManager.default.createDirectory(at: avdRoot, withIntermediateDirectories: true)
        try Data("AvdId=Pixel_6_Pro\nhw.device.name=pixel_6_pro\n".utf8)
            .write(to: avdRoot.appendingPathComponent("config.ini"))
        let store = AndroidDeviceArtStore(
            dataDirectory: root.appendingPathComponent("data", isDirectory: true),
            manifest: manifest,
            fetcher: NeverAnsweringArtFetcher()
        )
        let resolver = AndroidAVDDeviceFrameResolver(
            avdDirectory: avdDirectory,
            sdkRoots: [root.appendingPathComponent("sdk", isDirectory: true)],
            artStore: store
        )
        let started = ContinuousClock.now
        #expect(await resolver.resolveDeviceFrame(
            forAVDName: fixture.avdName,
            screenGeometry: try Self.screenGeometry(scale: 1)
        ) == nil)
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    @Test("A frame turned off on purpose stays off even with the profile's skin on this Mac", arguments: [
        "_no_skin",
        "1080x2400",
    ])
    func frameTurnedOffStaysOff(skinPath: String) async throws {
        let fixture = FrameFixture.make(maskSize: (width: 1_440, height: 3_120))
        var files = fixture.files
        files[fixture.configURL.path] = Data(
            "AvdId=Pixel_6_Pro\nhw.device.name=pixel_6_pro\nskin.path=\(skinPath)\n".utf8
        )
        let resolver = AndroidAVDDeviceFrameResolver(
            avdDirectory: fixture.avdDirectory,
            sdkRoots: [URL(fileURLWithPath: "/virtual/sdk", isDirectory: true)],
            fileSystem: FrameFixtureFileSystem(files: files)
        )

        #expect(await resolver.resolveDeviceFrame(
            forAVDName: fixture.avdName,
            screenGeometry: try Self.screenGeometry(scale: 1)
        ) == nil)
    }

    private static func screenGeometry(scale: Double) throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(
                x: 0,
                y: 0,
                width: 1_080 / scale,
                height: 2_340 / scale
            ),
            pixelSize: ScreenPixelSize(width: 1_080, height: 2_340),
            scale: scale
        )
    }

    private static func fullFrameRect() throws -> ScreenRect {
        try ScreenRect(x: 0, y: 0, width: 1_527, height: 3_289)
    }

    private static func landscapeScreenGeometry() throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 2_340, height: 1_080),
            pixelSize: ScreenPixelSize(width: 2_340, height: 1_080),
            scale: 1
        )
    }

    private static func landscapeFrameRect() throws -> ScreenRect {
        try ScreenRect(x: 0, y: 0, width: 3_289, height: 1_527)
    }

    private static func connection(
        raw: any AndroidRunnerSessionCapabilityConnection,
        resolver: any AndroidDeviceFrameResolving,
        avdName: String
    ) throws -> AndroidEmulatorSessionConnection {
        let deviceID = try DeviceID(
            namespace: .androidEmulator,
            nativeIdentifier: avdName
        )
        let token = GenerationToken(
            daemonBootID: "daemon-device-frame",
            deviceID: deviceID,
            bootIdentity: "12345678-1234-4234-8234-123456789abc",
            ordinal: 1,
            sessionID: "session-device-frame"
        )
        let cleanup = AndroidRunnerSessionCleanup(
            adbPath: "adb",
            serial: "emulator-5554",
            token: token,
            processSupervisor: AndroidRunnerProcessSupervisor(
                commandExecutor: FrameCommandExecutor()
            ),
            state: AndroidRunnerGenerationState(deviceKind: "Android Emulator"),
            timeoutNanoseconds: 1_000_000_000
        )
        return AndroidEmulatorSessionConnection(
            connection: raw,
            cleanup: cleanup,
            screenshotCapturer: AndroidScreenshotCapturer(),
            adbPath: "adb",
            serial: "emulator-5554",
            screenshotDeadlineNanoseconds: 1_000_000_000,
            deviceFrameResolver: resolver,
            avdName: avdName
        )
    }
}

/// The official `pixel_9_pro_fold` skin: no root `layout`, one folder per posture.
private struct FoldFixture {
    let avdName = "Trail_Fold"
    let avdDirectory = URL(fileURLWithPath: "/virtual/avd", isDirectory: true)
    let skinDirectory = URL(fileURLWithPath: "/virtual/sdk/skins/pixel_9_pro_fold", isDirectory: true)
    let files: [String: Data]

    static func make() -> Self {
        let fixture = Self(files: [:])
        let config = """
        AvdId=Trail_Fold
        skin.path=/virtual/sdk/skins/pixel_9_pro_fold
        """
        let closedLayout = """
        parts {
          device {
            display {
              width 1080
              height 2424
              x 0
              y 0
              corner_radius 75
            }
          }
          portrait {
            background {
              image back.webp
            }
            foreground {
              mask mask.webp
              cutout hole
            }
          }
        }
        layouts {
          portrait {
            width 1236
            height 2554
            event EV_SW:0:1
            part1 {
              name portrait
              x 0
              y 0
            }
            part2 {
              name device
              x 94
              y 70
            }
          }
        }
        """
        let defaultLayout = """
        parts {
          device {
            display {
              width 2076
              height 2152
              x 0
              y 0
            }
          }
          portrait {
            background {
              image back.webp
            }
            foreground {
              mask mask.webp
            }
          }
        }
        layouts {
          landscape {
            width 2204
            height 2274
            event EV_SW:0:1
            part1 {
              name portrait
              x 0
              y 0
            }
            part2 {
              name device
              x 62
              y 62
            }
          }
        }
        """
        func path(_ name: String) -> String {
            fixture.skinDirectory.appendingPathComponent(name).path
        }
        let files: [String: Data] = [
            fixture.configPath: Data(config.utf8),
            path("closed/layout"): Data(closedLayout.utf8),
            path("closed/back.webp"): FrameFixture.webP(width: 1_236, height: 2_554),
            path("closed/mask.webp"): FrameFixture.webP(width: 1_080, height: 2_424),
            path("default/layout"): Data(defaultLayout.utf8),
            path("default/back.webp"): FrameFixture.webP(width: 2_204, height: 2_274),
            path("default/mask.webp"): FrameFixture.webP(width: 2_076, height: 2_152),
        ]
        return Self(files: files)
    }

    private var configPath: String {
        avdDirectory
            .appendingPathComponent("\(avdName).avd", isDirectory: true)
            .appendingPathComponent("config.ini", isDirectory: false)
            .path
    }
}

private struct FrameFixture {
    let avdName = "Pixel_6_Pro"
    let avdDirectory = URL(fileURLWithPath: "/virtual/avd", isDirectory: true)
    let skinDirectory = URL(fileURLWithPath: "/virtual/sdk/skins/pixel_6_pro", isDirectory: true)
    let files: [String: Data]

    var configURL: URL {
        avdDirectory
            .appendingPathComponent("\(avdName).avd", isDirectory: true)
            .appendingPathComponent("config.ini", isDirectory: false)
    }

    var layoutURL: URL { skinDirectory.appendingPathComponent("layout", isDirectory: false) }

    static func make(
        maskSize: (width: Int, height: Int),
        cornerRadius: Int = 0,
        includeLandscape: Bool = false
    ) -> Self {
        let fixture = Self(files: [:])
        let config = """
        AvdId=Pixel_6_Pro
        skin.path=/virtual/sdk/skins/pixel_6_pro
        """
        let radius = cornerRadius > 0 ? "corner_radius \(cornerRadius)" : ""
        let landscapePart = includeLandscape ? """
          landscape {
            background {
              image land-back.webp
            }
            foreground {
              mask land-mask.webp
              cutout hole
            }
          }
        """ : ""
        let landscapeLayout = includeLandscape ? """
          landscape {
            width 3289
            height 1527
            part1 {
              name landscape
              x 0
              y 0
            }
            part2 {
              name device
              x 72
              y 1481
              rotation 3
            }
          }
        """ : ""
        let layout = """
        parts {
          device {
            display {
              width 1440
              height 3120
              x 0
              y 0
              \(radius)
            }
          }
          portrait {
            background {
              image back.webp
            }
            foreground {
              mask mask.webp
              cutout hole
            }
          }
        \(landscapePart)
        }
        layouts {
          portrait {
            width 1527
            height 3289
            part1 {
              name portrait
              x 0
              y 0
            }
            part2 {
              name device
              x 41
              y 72
            }
          }
        \(landscapeLayout)
        }
        """
        var files: [String: Data] = [
            fixture.configURL.path: Data(config.utf8),
            fixture.layoutURL.path: Data(layout.utf8),
            fixture.skinDirectory.appendingPathComponent("back.webp").path: webP(
                width: 1_527,
                height: 3_289
            ),
            fixture.skinDirectory.appendingPathComponent("mask.webp").path: webP(
                width: maskSize.width,
                height: maskSize.height
            ),
        ]
        if includeLandscape {
            files[fixture.skinDirectory.appendingPathComponent("land-back.webp").path] = webP(
                width: 3_289,
                height: 1_527
            )
            files[fixture.skinDirectory.appendingPathComponent("land-mask.webp").path] = webP(
                width: 3_120,
                height: 1_440
            )
        }
        return Self(files: files)
    }

    static func webP(width: Int, height: Int) -> Data {
        var data = Data("RIFF".utf8)
        data.append(littleEndian(UInt32(22)))
        data.append(Data("WEBP".utf8))
        data.append(Data("VP8X".utf8))
        data.append(littleEndian(UInt32(10)))
        data.append(contentsOf: [0, 0, 0, 0])
        data.append(threeByteLittleEndian(width - 1))
        data.append(threeByteLittleEndian(height - 1))
        return data
    }

    private static func littleEndian(_ value: UInt32) -> Data {
        Data([
            UInt8(value & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 24) & 0xFF),
        ])
    }

    private static func threeByteLittleEndian(_ value: Int) -> Data {
        Data([
            UInt8(value & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8((value >> 16) & 0xFF),
        ])
    }
}

private actor FrameFixtureFileSystem: AndroidDeviceFrameFileSystem {
    private let files: [String: Data]
    private(set) var readCount = 0

    init(files: [String: Data]) {
        self.files = files
    }

    func readFile(at url: URL, maximumBytes: Int) throws -> Data {
        readCount += 1
        guard let data = files[url.standardizedFileURL.path] else {
            throw FrameFixtureError.missingFile
        }
        guard data.count <= maximumBytes else { throw FrameFixtureError.fileTooLarge }
        return data
    }
}

private enum FrameFixtureError: Error {
    case missingFile
    case fileTooLarge
}

private actor FrameDebugEvents {
    struct Event: Sendable {
        let event: String
        let context: [String: String]
    }

    private(set) var events: [Event] = []

    func record(event: String, context: [String: String]) {
        events.append(Event(event: event, context: context))
    }
}

private actor FrameRawConnection: AndroidRunnerSessionCapabilityConnection {
    private let geometry: ScreenGeometry
    private(set) var geometryReadCount = 0

    init(geometry: ScreenGeometry) {
        self.geometry = geometry
    }

    func ping() async throws {}

    func screenGeometry() async throws -> ScreenGeometry {
        geometryReadCount += 1
        return geometry
    }

    func capturePerception(
        _: PerceptionRequest
    ) async throws -> PlatformPerceptionObservation {
        throw TrailError(code: .internal, message: "Not used by device-frame tests.")
    }

    func performInput(_: PlatformInputActionRequest) async throws -> PlatformActionResult {
        throw TrailError(code: .internal, message: "Not used by device-frame tests.")
    }

    func shutdown() async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }

    func recoverAbsence() async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }
}

private struct FrameCommandExecutor: AndroidCommandExecuting {
    func run(
        _: AndroidCommand,
        timeoutNanoseconds _: UInt64
    ) async throws -> AndroidCommandResult {
        AndroidCommandResult(
            termination: .exited(0),
            standardOutput: "",
            standardError: ""
        )
    }
}

/// Answers no request: the download it stands for hangs until cancelled.
private struct NeverAnsweringArtFetcher: AndroidDeviceArtFetching {
    func fetch(_ url: URL) async throws -> Data {
        try await Task.sleep(for: .seconds(3_600))
        return Data()
    }
}
