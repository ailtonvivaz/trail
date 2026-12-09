import Foundation
import Synchronization
import Testing
import TrailIOSDeviceFrame
import TrailRuntime

@Suite("DeviceKit frame buttons by adapter")
struct IOSDeviceFrameButtonsTests {
    private static let manifest = #"""
    {
      "identifier": "com.apple.dt.devicekit.chrome.phone11",
      "images": {
        "composite": "PhoneComposite",
        "devicePadding": { "top": 0, "left": 9, "bottom": 0, "right": 9 }
      },
      "inputs": [
        { "name": "volume-up", "type": "button", "image": "Vol", "imageDown": "VolDn",
          "onTop": false, "anchor": "left", "align": "leading", "usagePage": 12, "usage": 233,
          "offsets": { "normal": { "x": 8, "y": 40 }, "rollover": { "x": 3, "y": 40 } } }
      ],
      "paths": { "simpleOutsideBorder": { "cornerRadiusX": 80, "cornerRadiusY": 80 } }
    }
    """#

    @Test("A source that presses keeps the button as pressable artwork; one that does not draws it into the shell")
    func pressableFlag() async throws {
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 402, height: 874),
            pixelSize: ScreenPixelSize(width: 1206, height: 2622),
            scale: 3
        )
        let pressing = try await Self.frame(pressable: true, geometry: geometry)
        let drawn = try await Self.frame(pressable: false, geometry: geometry)

        #expect(pressing.buttons.map(\.button) == [.volumeUp])
        #expect(drawn.buttons.isEmpty)
    }

    @Test("Without pressable buttons the resolver exposes no hardware button usages")
    func noUsagesWhenNotPressable() async throws {
        let (resolver, cleanup) = try Self.resolver(pressable: false)
        defer { cleanup() }

        #expect(try await resolver.hardwareButtons().isEmpty)
    }

    private static func frame(pressable: Bool, geometry: ScreenGeometry) async throws -> PlatformDeviceFrame {
        let (resolver, cleanup) = try resolver(pressable: pressable)
        defer { cleanup() }
        return try #require(try await resolver.resolve(screenGeometry: geometry))
    }

    private static func resolver(pressable: Bool) throws -> (IOSDeviceFrameResolver, () -> Void) {
        let root = try IOSModelDeviceTypeSourceTests.makeRoot()
        try IOSModelDeviceTypeSourceTests.writeBundle(
            "iPhone 17 Pro.simdevicetype", model: "iPhone18,1", chrome: "phone11", in: root
        )
        let chromeRoot = root.appendingPathComponent("Chrome", isDirectory: true)
        let resources = chromeRoot.appendingPathComponent("phone11.devicechrome/Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try Data(manifest.utf8).write(to: resources.appendingPathComponent("chrome.json"))
        let resolver = IOSDeviceFrameResolver(
            deviceUDID: "PHYSICAL-1",
            deviceTypeSource: IOSModelDeviceTypeSource(modelIdentifier: "iPhone18,1", directories: [root]),
            pressableButtons: pressable,
            chromeRoot: chromeRoot,
            renderer: FixtureFrameRenderer()
        )
        return (resolver, { try? FileManager.default.removeItem(at: root) })
    }
}

/// Renders every PDF as a small PNG stand-in; the composite is the size the 402x874 screen needs.
private struct FixtureFrameRenderer: IOSDeviceFrameRendering {
    func renderPDF(at url: URL, scale _: Double) throws -> IOSDeviceFrameRaster {
        let name = url.deletingPathExtension().lastPathComponent
        let size = name == "PhoneComposite"
            ? try ScreenPixelSize(width: 872, height: 1816)
            : try ScreenPixelSize(width: 8, height: 8)
        return IOSDeviceFrameRaster(png: Data("png-\(name)".utf8), pixelSize: size)
    }

    func composeNineSlice(_ composition: IOSDeviceFrameNineSliceComposition) throws -> IOSDeviceFrameRaster {
        IOSDeviceFrameRaster(png: Data("composed".utf8), pixelSize: composition.frameSize)
    }

    func rotate(_ raster: IOSDeviceFrameRaster, by _: IOSDeviceFrameRotation) throws -> IOSDeviceFrameRaster {
        raster
    }
}
