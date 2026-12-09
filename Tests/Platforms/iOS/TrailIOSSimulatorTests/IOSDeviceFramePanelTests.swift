import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSSimulator
import TrailIOSDeviceFrame

@Suite("iOS DeviceKit frame follows the lit panel")
struct IOSDeviceFramePanelTests {
    private static let duoCapabilitiesPath =
        "/Library/Developer/CoreSimulator/Profiles/DeviceTypes/iPhone Duo.simdevicetype/Contents/Resources/capabilities.plist"

    @Test("Radii turn clockwise with the content rotation and scale to frame pixels")
    func radiiPerQuarterTurn() throws {
        let native = DeviceFrameNativeRadii(upperLeft: 1, upperRight: 2, lowerRight: 3, lowerLeft: 4)
        let expected: [(Double, Double, Double, Double)] = [
            (1, 2, 3, 4),
            (4, 1, 2, 3),
            (3, 4, 1, 2),
            (2, 3, 4, 1),
        ]
        for (turns, corners) in expected.enumerated() {
            let radii = try native.uprightCornerRadii(quarterTurns: turns, pixelsPerPoint: 2)
            let want = try DeviceFrameCornerRadii(
                topLeft: corners.0 * 2,
                topRight: corners.1 * 2,
                bottomRight: corners.2 * 2,
                bottomLeft: corners.3 * 2
            )
            #expect(radii == want, "quarter turns: \(turns)")
        }
        #expect(
            try native.uprightCornerRadii(quarterTurns: 5, pixelsPerPoint: 1)
                == native.uprightCornerRadii(quarterTurns: 1, pixelsPerPoint: 1)
        )
    }

    @Test("A folded cover uses its own chrome and asymmetric radii; unfolding swaps the frame")
    func coverThenInnerPanel() async throws {
        let root = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        for chrome in ["phone14", "phone15"] {
            try Self.writeCompositeManifest(root: root, chrome: chrome)
        }
        let executor = PanelCommandExecutor(responses: Self.duoResponses(capabilities: Self.fakeCapabilities))
        let resolver = IOSDeviceFrameResolver(
            deviceUDID: "SIM-1",
            xcrunPath: "/test/xcrun",
            commandExecutor: executor,
            chromeRoot: root,
            renderer: PanelFrameRenderer()
        )

        let cover = try #require(try await resolver.resolve(
            screenGeometry: try Self.geometry(screenID: 1, posture: .folded, width: 466, height: 678, rotation: 0)
        ))
        let inner = try #require(try await resolver.resolve(
            screenGeometry: try Self.geometry(screenID: 3, posture: .unfolded, width: 678, height: 466, rotation: 1)
        ))

        #expect(cover.cornerRadii == (try DeviceFrameCornerRadii(
            topLeft: 16, topRight: 118, bottomRight: 118, bottomLeft: 16
        )))
        #expect(cover.sourceRevision.hasPrefix("devicekit-com.apple.dt.devicekit.chrome.phone15-display1-"))
        #expect(inner.cornerRadii == (try DeviceFrameCornerRadii(
            topLeft: 110, topRight: 110, bottomRight: 110, bottomLeft: 110
        )))
        #expect(inner.sourceRevision.hasPrefix("devicekit-com.apple.dt.devicekit.chrome.phone14-display3-"))
        #expect(cover.sourceRevision != inner.sourceRevision)
        // devices, devicetypes, profile, capabilities: the plist is read once for both panels.
        #expect(await executor.commands().count == 4)
    }

    @Test("Before a panel is known, the shell takes the default chrome's panel radii")
    func shellWithoutLitPanel() async throws {
        let root = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.writeCompositeManifest(root: root, chrome: "phone15")
        let resolver = IOSDeviceFrameResolver(
            deviceUDID: "SIM-1",
            xcrunPath: "/test/xcrun",
            commandExecutor: PanelCommandExecutor(responses: Self.duoResponses(capabilities: Self.fakeCapabilities)),
            chromeRoot: root,
            renderer: PanelFrameRenderer()
        )
        // A cached shell while the device boots or the mirror connects: no display yet.
        let shell = try #require(try await resolver.resolve(
            screenGeometry: try ScreenGeometry(
                viewportInScreenPoints: try ScreenRect(x: 0, y: 0, width: 466, height: 678),
                scale: 3,
                devicePhysicalOrientation: .portrait
            )
        ))
        // The cover's own corners (square on the hinge side), not one radius for all four.
        #expect(shell.cornerRadii == (try DeviceFrameCornerRadii(
            topLeft: 16, topRight: 118, bottomRight: 118, bottomLeft: 16
        )))
    }

    @Test("Without per-corner radii the chrome derivation still applies")
    func fallsBackToDerivedRadii() async throws {
        let root = try Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.writeCompositeManifest(root: root, chrome: "phone15")
        let capabilities = #"{"capabilities":{"displays":[{"screenID":1,"chromeIdentifier":"com.apple.dt.devicekit.chrome.phone15"}]}}"#
        let resolver = IOSDeviceFrameResolver(
            deviceUDID: "SIM-1",
            xcrunPath: "/test/xcrun",
            commandExecutor: PanelCommandExecutor(responses: Self.duoResponses(capabilities: capabilities)),
            chromeRoot: root,
            renderer: PanelFrameRenderer()
        )
        let frame = try #require(try await resolver.resolve(
            screenGeometry: try Self.geometry(screenID: 1, posture: .folded, width: 466, height: 678, rotation: 0)
        ))
        // 80 pt * 2 - inset ((2000 - 932) / 2 = 534) clamps to zero on this oversized fake art.
        #expect(frame.cornerRadii == (try DeviceFrameCornerRadii(
            topLeft: 0, topRight: 0, bottomRight: 0, bottomLeft: 0
        )))
    }

    @Test("The real Duo cover resolves its asymmetric radii through the resolver")
    func realDuoCover() async throws {
        let chrome = "/Library/Developer/DeviceKit/Chrome/phone15.devicechrome"
        guard FileManager.default.fileExists(atPath: Self.duoCapabilitiesPath),
              FileManager.default.fileExists(atPath: chrome),
              let json = Self.plistJSON(Self.duoCapabilitiesPath)
        else {
            return
        }
        let resolver = IOSDeviceFrameResolver(
            deviceUDID: "SIM-1",
            xcrunPath: "/test/xcrun",
            commandExecutor: PanelCommandExecutor(responses: Self.duoResponses(capabilities: json)),
            renderer: PanelFrameRenderer()
        )
        let frame = try #require(try await resolver.resolve(
            screenGeometry: try Self.geometry(screenID: 1, posture: .folded, width: 466, height: 678, rotation: 0)
        ))
        #expect(frame.cornerRadii == (try DeviceFrameCornerRadii(
            topLeft: 16, topRight: 118, bottomRight: 118, bottomLeft: 16
        )))
    }

    // MARK: - Fixtures

    private static let fakeCapabilities = #"""
    {"capabilities":{"displays":[
      {"screenID":1,"chromeIdentifier":"com.apple.dt.devicekit.chrome.phone15",
       "cornerRadiusUL":8,"cornerRadiusUR":59,"cornerRadiusLR":59,"cornerRadiusLL":8},
      {"screenID":3,"chromeIdentifier":"com.apple.dt.devicekit.chrome.phone14",
       "cornerRadiusUL":55,"cornerRadiusUR":55,"cornerRadiusLR":55,"cornerRadiusLL":55},
      {"screenID":2,"displayName":"TVOut"}
    ]}}
    """#

    private static func duoResponses(capabilities: String) -> [String] {
        [
            #"{"devices":{"rt":[{"udid":"SIM-1","deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-Duo"}]}}"#,
            #"{"devicetypes":[{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-Duo","bundlePath":"/tmp/fake-duo"}]}"#,
            #"{"chromeIdentifier":"com.apple.dt.devicekit.chrome.phone15"}"#,
            capabilities,
        ]
    }

    private static func geometry(
        screenID: Int,
        posture: DevicePosture,
        width: Double,
        height: Double,
        rotation: Int
    ) throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: try ScreenRect(x: 0, y: 0, width: width, height: height),
            scale: 3,
            devicePhysicalOrientation: .portrait,
            display: try ScreenDisplay(
                identifier: screenID,
                panelCount: 2,
                posture: posture,
                nativePixelSize: try ScreenPixelSize(width: 1_398, height: 2_034),
                contentRotation: rotation
            )
        )
    }

    private static func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-ios-device-frame-panel-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private static func writeCompositeManifest(root: URL, chrome: String) throws {
        let resources = root
            .appendingPathComponent("\(chrome).devicechrome", isDirectory: true)
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let manifest = #"""
        {"images":{"composite":"PhoneComposite"},
         "paths":{"simpleOutsideBorder":{"cornerRadiusX":80,"cornerRadiusY":80}}}
        """#
        try Data(manifest.utf8).write(to: resources.appendingPathComponent("chrome.json"))
    }

    /// Reads the property list natively (no `plutil` subprocess to spawn and reap).
    private static func plistJSON(_ path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path),
              let object = try? PropertyListSerialization.propertyList(from: data, format: nil),
              JSONSerialization.isValidJSONObject(object),
              let json = try? JSONSerialization.data(withJSONObject: object)
        else {
            return nil
        }
        return String(data: json, encoding: .utf8)
    }
}

private actor PanelCommandExecutor: SimulatorCommandExecuting {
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

/// Returns an oversized composite for any artwork so the lit panel's geometry always fits.
private struct PanelFrameRenderer: IOSDeviceFrameRendering {
    func renderPDF(at url: URL, scale _: Double) throws -> IOSDeviceFrameRaster {
        IOSDeviceFrameRaster(
            png: Data("png-\(url.deletingPathExtension().lastPathComponent)".utf8),
            pixelSize: try ScreenPixelSize(width: 2_000, height: 3_000)
        )
    }

    func composeNineSlice(
        _ composition: IOSDeviceFrameNineSliceComposition
    ) throws -> IOSDeviceFrameRaster {
        IOSDeviceFrameRaster(png: Data("nine".utf8), pixelSize: composition.frameSize)
    }

    func rotate(
        _ raster: IOSDeviceFrameRaster,
        by rotation: IOSDeviceFrameRotation
    ) throws -> IOSDeviceFrameRaster {
        let size = rotation.swapsDimensions
            ? try ScreenPixelSize(width: raster.pixelSize.height, height: raster.pixelSize.width)
            : raster.pixelSize
        return IOSDeviceFrameRaster(png: raster.png + Data("-\(rotation.rawValue)".utf8), pixelSize: size)
    }
}
