import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing
import TrailRuntime
@testable import TrailIOSSimulator
import TrailIOSDeviceFrame

@Suite("iOS DeviceKit frame resolver")
struct IOSDeviceFrameResolverTests {
    @Test("Resolves one real composite shell, preserves runner geometry, and memoizes it")
    func resolvesCompositeAndMemoizes() async throws {
        let root = try temporaryDirectory(named: "composite")
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.writeManifest(
            #"""
            {
              "identifier": "com.apple.dt.devicekit.chrome.phone11",
              "images": { "composite": "PhoneComposite" },
              "paths": {
                "simpleOutsideBorder": { "cornerRadiusX": 80, "cornerRadiusY": 80 }
              }
            }
            """#,
            root: root,
            chrome: "phone11"
        )
        let executor = FrameCommandExecutor(responses: Self.commandResponses())
        let renderer = RecordingFrameRenderer(compositeSize: try ScreenPixelSize(width: 872, height: 1816))
        let resolver = IOSDeviceFrameResolver(
            deviceUDID: "SIM-1",
            xcrunPath: "/test/xcrun",
            commandExecutor: executor,
            chromeRoot: root,
            renderer: renderer
        )
        let geometry = try Self.geometry(width: 402, height: 874, scale: 3, orientation: .portrait)

        async let first = resolver.resolve(screenGeometry: geometry)
        async let second = resolver.resolve(screenGeometry: geometry)
        let frames = try await [first, second]
        let frame = try #require(frames[0])
        let expectedFrameSize = try ScreenPixelSize(width: 872, height: 1816)
        let expectedDisplayRect = try ScreenRect(x: 34, y: 34, width: 804, height: 1748)
        let expectedCornerRadii = try DeviceFrameCornerRadii(
            topLeft: 126,
            topRight: 126,
            bottomRight: 126,
            bottomLeft: 126
        )
        let expectedLayerRect = try ScreenRect(x: 0, y: 0, width: 872, height: 1816)

        #expect(frames[0] == frames[1])
        #expect(frame.screenGeometry == geometry)
        #expect(frame.frameSize == expectedFrameSize)
        #expect(frame.displayRect == expectedDisplayRect)
        #expect(frame.cornerRadii == expectedCornerRadii)
        #expect(frame.layers.count == 1)
        #expect(frame.layers[0].role == .shellUnderlay)
        #expect(frame.layers[0].maskPolarity == nil)
        #expect(frame.layers[0].destinationRect == expectedLayerRect)
        #expect(!frame.sourceRevision.contains(root.path))
        // devices, devicetypes, profile, capabilities (panel radii are looked up even without a
        // lit panel).
        #expect(await executor.commands().count == 4)
        #expect(renderer.renderedNames() == ["PhoneComposite"])
        #expect(renderer.rotationCount() == 1)
        #expect(renderer.compositionCount() == 0)
    }

    @Test("Insets the body by the device padding and draws under-body buttons first")
    func nineSliceHonorsDevicePaddingAndButtonLayering() async throws {
        let root = try temporaryDirectory(named: "padding")
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.writeManifest(
            #"""
            {
              "identifier": "com.apple.dt.devicekit.chrome.phone13",
              "images": {
                "topLeft": "TL", "top": "Top", "topRight": "TR", "right": "Right",
                "bottomRight": "BR", "bottom": "Bottom", "bottomLeft": "BL", "left": "Left",
                "sizing": { "leftWidth": 17, "rightWidth": 17, "topHeight": 17, "bottomHeight": 17 },
                "devicePadding": { "top": 0, "left": 9, "bottom": 0, "right": 9 }
              },
              "inputs": [
                { "image": "Under", "onTop": false, "anchor": "left", "align": "leading",
                  "offsets": { "normal": { "x": 8, "y": 40 } } },
                { "image": "Over", "onTop": true, "anchor": "right", "align": "leading",
                  "offsets": { "normal": { "x": -8, "y": 60 } } }
              ],
              "paths": {
                "simpleOutsideBorder": { "cornerRadiusX": 40, "cornerRadiusY": 40 }
              }
            }
            """#,
            root: root,
            chrome: "phone13"
        )
        let executor = FrameCommandExecutor(responses: Self.commandResponses(chrome: "phone13"))
        let renderer = RecordingFrameRenderer(compositeSize: try ScreenPixelSize(width: 1, height: 1))
        let resolver = IOSDeviceFrameResolver(
            deviceUDID: "SIM-1",
            xcrunPath: "/test/xcrun",
            commandExecutor: executor,
            chromeRoot: root,
            renderer: renderer
        )
        let geometry = try Self.geometry(width: 100, height: 200, scale: 2, orientation: .portrait)

        let frame = try #require(try await resolver.resolve(screenGeometry: geometry))
        // 200 x 400 screen + 34 px bezel per side + 18 px of padding left and right.
        #expect(frame.frameSize == (try ScreenPixelSize(width: 304, height: 468)))
        #expect(frame.displayRect == (try ScreenRect(x: 52, y: 34, width: 200, height: 400)))
        // The screen is 34 px inside the body, the outer radius is 80 px.
        #expect(frame.cornerRadii == (try DeviceFrameCornerRadii(
            topLeft: 46, topRight: 46, bottomRight: 46, bottomLeft: 46
        )))

        let compositions = renderer.compositions()
        try #require(compositions.count == 2)
        // The case alone first: it tiles the frame minus the padding, its top-left corner past it.
        let casePieces = compositions[0].pieces
        #expect(casePieces.count == 8)
        #expect(casePieces[4].destinationRect.x == 18)
        #expect(casePieces[4].destinationRect.y == 0)
        // Then the buttons around it: the under-body one first, anchored to the whole frame, the
        // case over it, the over-body one last.
        let pieces = compositions[1].pieces
        #expect(pieces.count == 3)
        #expect(pieces[0].raster.png == Data("png-Under".utf8))
        #expect(pieces[0].destinationRect == (try ScreenRect(x: 16, y: 80, width: 8, height: 8)))
        #expect(pieces[1].raster.png == Data("nine-304x468".utf8))
        #expect(pieces[2].raster.png == Data("png-Over".utf8))
        #expect(pieces[2].destinationRect == (try ScreenRect(x: 280, y: 120, width: 8, height: 8)))
    }

    @Test("A pressable button keeps its cap apart: resting, slid out and pressed, never baked into the shell")
    func pressableButtonCapIsSeparateArtwork() async throws {
        let root = try temporaryDirectory(named: "pressable")
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.writeManifest(
            #"""
            {
              "identifier": "com.apple.dt.devicekit.chrome.phone13",
              "images": {
                "topLeft": "TL", "top": "Top", "topRight": "TR", "right": "Right",
                "bottomRight": "BR", "bottom": "Bottom", "bottomLeft": "BL", "left": "Left",
                "sizing": { "leftWidth": 17, "rightWidth": 17, "topHeight": 17, "bottomHeight": 17 },
                "devicePadding": { "top": 0, "left": 9, "bottom": 0, "right": 9 }
              },
              "inputs": [
                { "name": "volume-up", "type": "button", "image": "Vol", "imageDown": "VolDn",
                  "onTop": false, "anchor": "left", "align": "leading",
                  "offsets": { "normal": { "x": 8, "y": 40 }, "rollover": { "x": 3, "y": 40 } } }
              ],
              "paths": {
                "simpleOutsideBorder": { "cornerRadiusX": 40, "cornerRadiusY": 40 }
              }
            }
            """#,
            root: root,
            chrome: "phone13"
        )
        let executor = FrameCommandExecutor(responses: Self.commandResponses(chrome: "phone13"))
        let renderer = RecordingFrameRenderer(compositeSize: try ScreenPixelSize(width: 1, height: 1))
        let resolver = IOSDeviceFrameResolver(
            deviceUDID: "SIM-1",
            xcrunPath: "/test/xcrun",
            commandExecutor: executor,
            chromeRoot: root,
            renderer: renderer
        )
        let geometry = try Self.geometry(width: 100, height: 200, scale: 2, orientation: .portrait)

        let frame = try #require(try await resolver.resolve(screenGeometry: geometry))
        // Only the case is composed: the cap is not part of the shell.
        #expect(renderer.compositions().count == 1)
        let button = try #require(frame.buttons.first)
        #expect(button.button == .volumeUp)
        let artwork = try #require(button.artwork)
        #expect(artwork.restRect == (try ScreenRect(x: 16, y: 80, width: 8, height: 8)))
        #expect(artwork.revealedRect == (try ScreenRect(x: 6, y: 80, width: 8, height: 8)))
        #expect(artwork.image.data == Data("png-Vol".utf8))
        #expect(artwork.pressedImage?.data == Data("png-VolDn".utf8))
        // The recording renderer reads no pixels, so it has no well to give.
        #expect(artwork.well == nil)
    }

    @Test("Falls back to the chrome's nine-slice when the composite was drawn for another screen aspect")
    func compositeForAnotherAspectFallsBackToNineSlice() async throws {
        let root = try temporaryDirectory(named: "uneven-composite")
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.writeManifest(
            #"""
            {
              "identifier": "com.apple.dt.devicekit.chrome.phone12",
              "images": {
                "composite": "PhoneComposite",
                "topLeft": "TL", "top": "Top", "topRight": "TR", "right": "Right",
                "bottomRight": "BR", "bottom": "Bottom", "bottomLeft": "BL", "left": "Left",
                "sizing": { "leftWidth": 18, "rightWidth": 18, "topHeight": 18, "bottomHeight": 18 }
              },
              "paths": {
                "simpleOutsideBorder": { "cornerRadiusX": 80, "cornerRadiusY": 80 }
              }
            }
            """#,
            root: root,
            chrome: "phone12"
        )
        let executor = FrameCommandExecutor(responses: Self.commandResponses(chrome: "phone12"))
        // 474 x 990 pt composite (the 17 Pro Max's) around a 420 x 912 pt screen (the Air's): the
        // centred screen would sit 27 pt from the sides and 39 pt from the top and bottom.
        let renderer = RecordingFrameRenderer(compositeSize: try ScreenPixelSize(width: 948, height: 1980))
        let resolver = IOSDeviceFrameResolver(
            deviceUDID: "SIM-1",
            xcrunPath: "/test/xcrun",
            commandExecutor: executor,
            chromeRoot: root,
            renderer: renderer
        )
        let geometry = try Self.geometry(width: 420, height: 912, scale: 2, orientation: .portrait)

        let frame = try #require(try await resolver.resolve(screenGeometry: geometry))

        #expect(frame.frameSize == (try ScreenPixelSize(width: 912, height: 1896)))
        #expect(frame.displayRect == (try ScreenRect(x: 36, y: 36, width: 840, height: 1824)))
        #expect(renderer.compositionCount() == 1)
    }

    @Test("Keeps an evenly framed composite even when the chrome also ships nine-slice artwork")
    func evenCompositeIsKeptOverNineSlice() async throws {
        let root = try temporaryDirectory(named: "even-composite")
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.writeManifest(
            #"""
            {
              "identifier": "com.apple.dt.devicekit.chrome.phone12",
              "images": {
                "composite": "PhoneComposite",
                "topLeft": "TL", "top": "Top", "topRight": "TR", "right": "Right",
                "bottomRight": "BR", "bottom": "Bottom", "bottomLeft": "BL", "left": "Left",
                "sizing": { "leftWidth": 18, "rightWidth": 18, "topHeight": 18, "bottomHeight": 18 }
              }
            }
            """#,
            root: root,
            chrome: "phone12"
        )
        let executor = FrameCommandExecutor(responses: Self.commandResponses(chrome: "phone12"))
        let renderer = RecordingFrameRenderer(compositeSize: try ScreenPixelSize(width: 948, height: 1980))
        let resolver = IOSDeviceFrameResolver(
            deviceUDID: "SIM-1",
            xcrunPath: "/test/xcrun",
            commandExecutor: executor,
            chromeRoot: root,
            renderer: renderer
        )
        // The 17 Pro Max's own screen: 17 pt of bezel on every side.
        let geometry = try Self.geometry(width: 440, height: 956, scale: 2, orientation: .portrait)

        let frame = try #require(try await resolver.resolve(screenGeometry: geometry))

        #expect(frame.frameSize == (try ScreenPixelSize(width: 948, height: 1980)))
        #expect(renderer.compositionCount() == 0)
    }

    @Test("Sets a composite inside the device padding, so a button's slide-out lies past the case")
    func compositeHonorsDevicePadding() async throws {
        let root = try temporaryDirectory(named: "padded-composite")
        defer { try? FileManager.default.removeItem(at: root) }
        // The 17 Pro's phone11: a composite that is the body alone, 9 pt of padding left and right.
        try Self.writeManifest(
            #"""
            {
              "identifier": "com.apple.dt.devicekit.chrome.phone11",
              "images": {
                "composite": "PhoneComposite",
                "devicePadding": { "top": 0, "left": 9, "bottom": 0, "right": 9 }
              },
              "inputs": [
                { "name": "power", "type": "button", "image": "Power",
                  "onTop": false, "anchor": "right", "align": "leading",
                  "offsets": { "normal": { "x": -8, "y": 262 }, "rollover": { "x": -3, "y": 262 } } }
              ],
              "paths": {
                "simpleOutsideBorder": { "cornerRadiusX": 80, "cornerRadiusY": 80 }
              }
            }
            """#,
            root: root,
            chrome: "phone11"
        )
        let executor = FrameCommandExecutor(responses: Self.commandResponses())
        let renderer = RecordingFrameRenderer(compositeSize: try ScreenPixelSize(width: 872, height: 1816))
        let resolver = IOSDeviceFrameResolver(
            deviceUDID: "SIM-1",
            xcrunPath: "/test/xcrun",
            commandExecutor: executor,
            chromeRoot: root,
            renderer: renderer
        )
        let geometry = try Self.geometry(width: 402, height: 874, scale: 3, orientation: .portrait)

        let frame = try #require(try await resolver.resolve(screenGeometry: geometry))

        #expect(frame.frameSize == (try ScreenPixelSize(width: 908, height: 1816)))
        #expect(frame.displayRect == (try ScreenRect(x: 52, y: 34, width: 804, height: 1748)))
        let compositions = renderer.compositions()
        try #require(compositions.count == 1)
        #expect(compositions[0].pieces.map(\.destinationRect) == [
            try ScreenRect(x: 18, y: 0, width: 872, height: 1816),
        ])
        // The case ends at 890; slid out, the cap reaches past it into the padding.
        let artwork = try #require(frame.buttons.first?.artwork)
        #expect(artwork.revealedRect.x + artwork.revealedRect.width > 890)
    }

    @Test("Uses a real nine-slice manifest when DeviceKit does not provide composite artwork")
    func resolvesNineSlice() async throws {
        let root = try temporaryDirectory(named: "nine-slice")
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.writeManifest(
            #"""
            {
              "identifier": "com.apple.dt.devicekit.chrome.phone13",
              "images": {
                "topLeft": "TL", "top": "Top", "topRight": "TR", "right": "Right",
                "bottomRight": "BR", "bottom": "Bottom", "bottomLeft": "BL", "left": "Left",
                "sizing": { "leftWidth": 17, "rightWidth": 17, "topHeight": 17, "bottomHeight": 17 }
              },
              "paths": {
                "simpleOutsideBorder": { "cornerRadiusX": 40, "cornerRadiusY": 40 }
              }
            }
            """#,
            root: root,
            chrome: "phone13"
        )
        let executor = FrameCommandExecutor(responses: Self.commandResponses(chrome: "phone13"))
        let renderer = RecordingFrameRenderer(compositeSize: try ScreenPixelSize(width: 1, height: 1))
        let resolver = IOSDeviceFrameResolver(
            deviceUDID: "SIM-1",
            xcrunPath: "/test/xcrun",
            commandExecutor: executor,
            chromeRoot: root,
            renderer: renderer
        )
        let geometry = try Self.geometry(width: 100, height: 200, scale: 2, orientation: .portrait)

        let frame = try #require(try await resolver.resolve(screenGeometry: geometry))
        let expectedFrameSize = try ScreenPixelSize(width: 268, height: 468)
        let expectedDisplayRect = try ScreenRect(x: 34, y: 34, width: 200, height: 400)

        #expect(frame.frameSize == expectedFrameSize)
        #expect(frame.displayRect == expectedDisplayRect)
        #expect(frame.layers[0].role == .shellUnderlay)
        #expect(frame.layers[0].pixelSize == frame.frameSize)
        #expect(renderer.compositionCount() == 1)
        #expect(renderer.lastCompositionPieceCount() == 8)
        #expect(renderer.renderedNames().sorted() == [
            "BL", "BR", "Bottom", "Left", "Right", "TL", "TR", "Top",
        ])
    }

    @Test("Rotates the resolved physical shell with the runner's live landscape geometry")
    func rotatesForLandscapeGeometry() async throws {
        let root = try temporaryDirectory(named: "landscape")
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.writeManifest(
            #"""
            {
              "identifier": "com.apple.dt.devicekit.chrome.phone11",
              "images": { "composite": "PhoneComposite" },
              "paths": {
                "simpleOutsideBorder": { "cornerRadiusX": 80, "cornerRadiusY": 80 }
              }
            }
            """#,
            root: root,
            chrome: "phone11"
        )
        let executor = FrameCommandExecutor(responses: Self.commandResponses())
        let renderer = RecordingFrameRenderer(compositeSize: try ScreenPixelSize(width: 872, height: 1816))
        let resolver = IOSDeviceFrameResolver(
            deviceUDID: "SIM-1",
            xcrunPath: "/test/xcrun",
            commandExecutor: executor,
            chromeRoot: root,
            renderer: renderer
        )
        let geometry = try Self.geometry(
            width: 874,
            height: 402,
            scale: 3,
            orientation: .landscapeLeft
        )

        let frame = try #require(try await resolver.resolve(screenGeometry: geometry))
        let expectedFrameSize = try ScreenPixelSize(width: 1816, height: 872)
        let expectedDisplayRect = try ScreenRect(x: 34, y: 34, width: 1748, height: 804)

        #expect(frame.screenGeometry == geometry)
        #expect(frame.frameSize == expectedFrameSize)
        #expect(frame.displayRect == expectedDisplayRect)
        #expect(frame.sourceRevision.hasSuffix("counterclockwise"))
        #expect(renderer.lastRotation() == .counterclockwise)
    }

    @Test("Returns typed unavailable when DeviceKit lacks usable shell artwork")
    func returnsNilForIncompleteArtwork() async throws {
        let root = try temporaryDirectory(named: "incomplete")
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.writeManifest(
            #"""
            {
              "identifier": "com.apple.dt.devicekit.chrome.phone13",
              "images": { "topLeft": "TL" }
            }
            """#,
            root: root,
            chrome: "phone13"
        )
        let executor = FrameCommandExecutor(responses: Self.commandResponses(chrome: "phone13"))
        let renderer = RecordingFrameRenderer(compositeSize: try ScreenPixelSize(width: 1, height: 1))
        let resolver = IOSDeviceFrameResolver(
            deviceUDID: "SIM-1",
            xcrunPath: "/test/xcrun",
            commandExecutor: executor,
            chromeRoot: root,
            renderer: renderer
        )

        let frame = try await resolver.resolve(screenGeometry: try Self.geometry(
            width: 100,
            height: 200,
            scale: 2,
            orientation: .portrait
        ))

        #expect(frame == nil)
        #expect(renderer.renderedNames().isEmpty)
    }

    @Test("CoreGraphics rasterizes local DeviceKit-style PDF artwork at scale two")
    func rendersPDFAtConfiguredScale() throws {
        let root = try temporaryDirectory(named: "pdf")
        defer { try? FileManager.default.removeItem(at: root) }
        let pdf = root.appendingPathComponent("chrome.pdf")
        try Self.writePDF(to: pdf, width: 11, height: 13)

        let raster = try CoreGraphicsIOSDeviceFrameRenderer().renderPDF(at: pdf, scale: 2)
        let expectedPixelSize = try ScreenPixelSize(width: 22, height: 26)

        #expect(raster.pixelSize == expectedPixelSize)
        #expect(raster.png.starts(with: Data([0x89, 0x50, 0x4E, 0x47])))
        let image = try #require(CGImageSourceCreateWithData(raster.png as CFData, nil))
        #expect(CGImageSourceGetCount(image) == 1)
    }

    @Test("A button's well is opaque only where the case is fully transparent, top row first")
    func wellFollowsCaseTransparency() throws {
        // 3 x 2 case: the top-left pixel is clear, the bottom-left is the translucent case edge,
        // the rest is solid.
        let alphas: [[UInt8]] = [[0, 255, 255], [51, 255, 255]]
        let caseRaster = try Self.raster(alphas: alphas)

        let renderer = CoreGraphicsIOSDeviceFrameRenderer()
        let well = try #require(try renderer.transparentWell(
            of: caseRaster,
            in: try ScreenRect(x: 0, y: 0, width: 2, height: 2)
        ))

        #expect(well.pixelSize == (try ScreenPixelSize(width: 2, height: 2)))
        #expect(try Self.alphas(of: well) == [[255, 0], [0, 0]])
    }

    @Test(
        "Turning artwork carries its top-left corner where the frame rects go, never mirrored",
        arguments: [
            (IOSDeviceFrameRotation.clockwise, [[255, 0], [255, 255], [255, 255]] as [[UInt8]]),
            (.counterclockwise, [[255, 255], [255, 255], [0, 255]]),
            (.upsideDown, [[255, 255, 255], [255, 255, 0]]),
        ]
    )
    func rotationTurnsWithoutMirroring(rotation: IOSDeviceFrameRotation, expected: [[UInt8]]) throws {
        // 3 x 2 artwork, clear only at its top-left. A flipped context drew the image mirrored, so
        // the case's padding and a button's well landed opposite to the rects turned with it: on
        // the iPad in landscape a cap showed inside the body and the screen sat off centre.
        let artwork = try Self.raster(alphas: [[0, 255, 255], [255, 255, 255]])

        let turned = try CoreGraphicsIOSDeviceFrameRenderer().rotate(artwork, by: rotation)

        #expect(try Self.alphas(of: turned) == expected)
    }

    @Test("A PDF page rasterizes upright: its top-left stays the PNG's top-left")
    func pdfRasterIsUpright() throws {
        let root = try temporaryDirectory(named: "pdf-upright")
        defer { try? FileManager.default.removeItem(at: root) }
        let pdf = root.appendingPathComponent("corner.pdf")
        // 3 x 2 pt page, PDF space (y up): only the top-left point is painted.
        var mediaBox = CGRect(x: 0, y: 0, width: 3, height: 2)
        let context = try #require(CGContext(pdf as CFURL, mediaBox: &mediaBox, nil))
        context.beginPDFPage(nil)
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 1, width: 1, height: 1))
        context.endPDFPage()
        context.closePDF()

        let raster = try CoreGraphicsIOSDeviceFrameRenderer().renderPDF(at: pdf, scale: 1)

        #expect(try Self.alphas(of: raster) == [[255, 0, 0], [0, 0, 0]])
    }

    @Test("Composition sets each upright piece at its top-left rect, unmirrored")
    func compositionIsUpright() throws {
        let piece = try Self.raster(alphas: [[255, 0], [0, 0]])
        let renderer = CoreGraphicsIOSDeviceFrameRenderer()

        let composed = try renderer.composeNineSlice(IOSDeviceFrameNineSliceComposition(
            frameSize: try ScreenPixelSize(width: 3, height: 3),
            pieces: [IOSDeviceFrameNineSlicePiece(
                raster: piece,
                destinationRect: try ScreenRect(x: 1, y: 0, width: 2, height: 2)
            )]
        ))
        let heldBack = try renderer.composeHeldBack(
            frameSize: try ScreenPixelSize(width: 3, height: 3),
            behind: [],
            caseRaster: composed,
            over: []
        )

        let expected: [[UInt8]] = [[0, 255, 0], [0, 0, 0], [0, 0, 0]]
        #expect(try Self.alphas(of: composed) == expected)
        #expect(try Self.alphas(of: heldBack) == expected)
    }

    @Test(
        "iPadOS gives the volume jobs by place: right on a top or bottom edge, upper on a side",
        arguments: [
            // iPad Pro 13-inch (M5): volume-up at 100 pt, volume-down at 163 pt down the right edge.
            (IOSDeviceFrameRotation.none, false), // portrait
            (.clockwise, false), // landscape right: the pair on the bottom, volume-up on the right
            (.counterclockwise, true), // landscape left: the pair on top, volume-up on the left
            (.upsideDown, true), // the pair on the left, volume-up below
        ]
    )
    func volumeJobsFollowPlace(rotation: IOSDeviceFrameRotation, swapped: Bool) {
        #expect(volumeJobsSwapped(onSideEdge: true, upAlong: 100, downAlong: 163, by: rotation) == swapped)
    }

    @Test("On a top edge the right button raises: a pair laid out the other way swaps upright")
    func topEdgeVolumeJobs() {
        #expect(!volumeJobsSwapped(onSideEdge: false, upAlong: 158, downAlong: 82, by: .none))
        #expect(volumeJobsSwapped(onSideEdge: false, upAlong: 82, downAlong: 158, by: .none))
    }

    private static func raster(alphas: [[UInt8]]) throws -> IOSDeviceFrameRaster {
        let height = alphas.count
        let width = alphas[0].count
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for (row, values) in alphas.enumerated() {
            for (column, alpha) in values.enumerated() {
                let index = (row * width + column) * 4
                pixels[index + 3] = alpha
            }
        }
        let image = try pixels.withUnsafeMutableBytes { buffer in
            try #require(CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            )?.makeImage())
        }
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        return IOSDeviceFrameRaster(png: data as Data, pixelSize: try ScreenPixelSize(width: width, height: height))
    }

    private static func alphas(of raster: IOSDeviceFrameRaster) throws -> [[UInt8]] {
        let source = try #require(CGImageSourceCreateWithData(raster.png as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let width = image.width
        let height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return (0 ..< height).map { row in
            (0 ..< width).map { column in pixels[(row * width + column) * 4 + 3] }
        }
    }

    private static func geometry(
        width: Double,
        height: Double,
        scale: Double,
        orientation: DevicePhysicalOrientation
    ) throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: try ScreenRect(x: 0, y: 0, width: width, height: height),
            pixelSize: try ScreenPixelSize(
                width: Int((width * scale).rounded()),
                height: Int((height * scale).rounded())
            ),
            scale: scale,
            devicePhysicalOrientation: orientation
        )
    }

    private static func commandResponses(chrome: String = "phone11") -> [String] {
        [
            #"{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-26-0":[{"udid":"SIM-1","deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"}]}}"#,
            #"{"devicetypes":[{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro","bundlePath":"/tmp/fake-device-type"}]}"#,
            #"{"chromeIdentifier":"com.apple.dt.devicekit.chrome.\#(chrome)"}"#,
        ]
    }

    private static func writeManifest(_ source: String, root: URL, chrome: String) throws {
        let resources = root
            .appendingPathComponent("\(chrome).devicechrome", isDirectory: true)
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try Data(source.utf8).write(to: resources.appendingPathComponent("chrome.json"))
    }

    private static func writePDF(to url: URL, width: CGFloat, height: CGFloat) throws {
        var mediaBox = CGRect(x: 0, y: 0, width: width, height: height)
        guard let context = CGContext(url as CFURL, mediaBox: &mediaBox, nil) else {
            throw TrailError(code: .internal, message: "Could not create test PDF.")
        }
        context.beginPDFPage(nil)
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.endPDFPage()
        context.closePDF()
    }
}

private actor FrameCommandExecutor: SimulatorCommandExecuting {
    private var responses: [String]
    private var observedCommands: [SimulatorCommand] = []

    init(responses: [String]) {
        self.responses = responses
    }

    func run(
        _ command: SimulatorCommand,
        timeoutNanoseconds _: UInt64
    ) throws -> SimulatorCommandResult {
        observedCommands.append(command)
        guard !responses.isEmpty else {
            throw TrailError(code: .internal, message: "Unexpected DeviceKit command.")
        }
        return SimulatorCommandResult(
            termination: .exited(0),
            standardOutput: responses.removeFirst(),
            standardError: ""
        )
    }

    nonisolated func start(_: SimulatorCommand) -> any SimulatorRunningCommand {
        preconditionFailure("Device frame resolution uses only finite commands.")
    }

    func commands() -> [SimulatorCommand] { observedCommands }
}

private final class RecordingFrameRenderer: IOSDeviceFrameRendering, Sendable {
    private struct State: Sendable {
        var renderedNames: [String] = []
        var compositions: [IOSDeviceFrameNineSliceComposition] = []
        var rotations: [IOSDeviceFrameRotation] = []
    }

    private let compositeSize: ScreenPixelSize
    private let state = Mutex(State())

    init(compositeSize: ScreenPixelSize) {
        self.compositeSize = compositeSize
    }

    func renderPDF(at url: URL, scale _: Double) throws -> IOSDeviceFrameRaster {
        let name = url.deletingPathExtension().lastPathComponent
        state.withLock { $0.renderedNames.append(name) }
        let size: ScreenPixelSize = switch name {
        case "PhoneComposite": compositeSize
        case "Top", "Bottom": try ScreenPixelSize(width: 1, height: 20)
        case "Left", "Right": try ScreenPixelSize(width: 20, height: 1)
        case "TL", "TR", "BR", "BL": try ScreenPixelSize(width: 20, height: 20)
        default: try ScreenPixelSize(width: 8, height: 8)
        }
        return IOSDeviceFrameRaster(png: Data("png-\(name)".utf8), pixelSize: size)
    }

    func compositions() -> [IOSDeviceFrameNineSliceComposition] {
        state.withLock { $0.compositions }
    }

    func composeNineSlice(
        _ composition: IOSDeviceFrameNineSliceComposition
    ) throws -> IOSDeviceFrameRaster {
        state.withLock { $0.compositions.append(composition) }
        return IOSDeviceFrameRaster(
            png: Data("nine-\(composition.frameSize.width)x\(composition.frameSize.height)".utf8),
            pixelSize: composition.frameSize
        )
    }

    func rotate(
        _ raster: IOSDeviceFrameRaster,
        by rotation: IOSDeviceFrameRotation
    ) throws -> IOSDeviceFrameRaster {
        state.withLock { $0.rotations.append(rotation) }
        let size = if rotation.swapsDimensions {
            try ScreenPixelSize(width: raster.pixelSize.height, height: raster.pixelSize.width)
        } else {
            raster.pixelSize
        }
        return IOSDeviceFrameRaster(
            png: raster.png + Data("-\(rotation.rawValue)".utf8),
            pixelSize: size
        )
    }

    func renderedNames() -> [String] { state.withLock(\.renderedNames) }
    func compositionCount() -> Int { state.withLock { $0.compositions.count } }
    func lastCompositionPieceCount() -> Int { state.withLock { $0.compositions.last?.pieces.count ?? 0 } }
    func rotationCount() -> Int { state.withLock { $0.rotations.count } }
    func lastRotation() -> IOSDeviceFrameRotation? { state.withLock { $0.rotations.last } }
}

private func temporaryDirectory(named name: String) throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("trail-ios-device-frame-tests", isDirectory: true)
        .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

@Suite("DeviceKit placeholder artwork")
struct IOSDeviceFramePlaceholderArtworkTests {
    @Test("DeviceKit's solid red 'unused' slab is a placeholder, a dark bezel is not")
    func detectsTheUnusedSlab() throws {
        let slab = try Self.solidRaster(red: 255, green: 38, blue: 0)
        let bezel = try Self.solidRaster(red: 28, green: 28, blue: 30)

        #expect(isUnusedPlaceholderArtwork(slab))
        #expect(!isUnusedPlaceholderArtwork(bezel))
    }

    @Test("A piece that cannot be decoded is treated as real artwork")
    func undecodablePieceIsNotJudged() throws {
        let raster = IOSDeviceFrameRaster(
            png: Data("not a png".utf8),
            pixelSize: try ScreenPixelSize(width: 4, height: 4)
        )

        #expect(!isUnusedPlaceholderArtwork(raster))
    }

    private static func solidRaster(red: UInt8, green: UInt8, blue: UInt8) throws -> IOSDeviceFrameRaster {
        let side = 8
        let context = try #require(CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(
            CGColor(
                red: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1
            )
        )
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)
        )
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return IOSDeviceFrameRaster(
            png: data as Data,
            pixelSize: try ScreenPixelSize(width: side, height: side)
        )
    }
}
