import Foundation
import TrailIOSShared
import Testing
import TrailIOSDeviceFrame
@testable import TrailIOSDevice
import TrailRuntime

@Suite("Physical iOS device frame")
struct IOSDeviceFrameTests {
    private static let udid = "00008130-001A2B3C4D5E6F78"
    // swiftlint:disable:next force_try
    private static let deviceID = try! DeviceID(namespace: .iOSDevice, nativeIdentifier: udid)

    private static let manifest = #"""
    {
      "identifier": "com.apple.dt.devicekit.chrome.phone11",
      "images": { "composite": "PhoneComposite" },
      "paths": { "simpleOutsideBorder": { "cornerRadiusX": 80, "cornerRadiusY": 80 } }
    }
    """#

    /// A DeviceTypes directory and a chrome root on disk, with a renderer that needs no real PDFs.
    private struct Fixture {
        let root: URL
        let resolvers: IOSDeviceFrameResolvers

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("trail-ios-device-frame-\(UUID().uuidString)", isDirectory: true)
            let bundle = root.appendingPathComponent("DeviceTypes/iPhone 17 Pro.simdevicetype/Contents/Resources", isDirectory: true)
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
            let profile: [String: Any] = [
                "modelIdentifier": "iPhone18,1",
                "chromeIdentifier": "com.apple.dt.devicekit.chrome.phone11",
            ]
            let capabilities: [String: Any] = [
                "capabilities": ["displays": [["displayType": "integrated", "width": 1206, "height": 2622, "scale": 3]]],
            ]
            try PropertyListSerialization.data(fromPropertyList: profile, format: .xml, options: 0)
                .write(to: bundle.appendingPathComponent("profile.plist"))
            try PropertyListSerialization.data(fromPropertyList: capabilities, format: .xml, options: 0)
                .write(to: bundle.appendingPathComponent("capabilities.plist"))
            let resources = root.appendingPathComponent("Chrome/phone11.devicechrome/Contents/Resources", isDirectory: true)
            try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
            try Data(IOSDeviceFrameTests.manifest.utf8).write(to: resources.appendingPathComponent("chrome.json"))
            resolvers = IOSDeviceFrameResolvers(
                directories: [root.appendingPathComponent("DeviceTypes", isDirectory: true)],
                chromeRoot: root.appendingPathComponent("Chrome", isDirectory: true),
                renderer: StubFrameRenderer()
            )
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    private static func descriptor(model: String) throws -> DeviceDescriptor {
        try IOSDeviceDescriptorMapper.descriptor(
            present: IOSPresentDevice(udid: udid, transports: [.usb], attachGeneration: 1),
            outcome: .values(IOSLockdownValues(
                deviceName: "Test iPhone", productType: model, productVersion: "27.0",
                passwordProtected: true, developerModeEnabled: true
            )),
            observedMonotonicNanoseconds: 1
        )
    }

    @Test("The shell of a model with a DeviceKit chrome is drawn without a Session")
    func shellFrame() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let frame = try #require(fixture.resolvers.frame(for: try Self.descriptor(model: "iPhone18,1")))

        let shell = try #require(try await frame.resolveShell())

        #expect(shell.frameSize == (try ScreenPixelSize(width: 872, height: 1816)))
        #expect(shell.displayRect == (try ScreenRect(x: 34, y: 34, width: 804, height: 1748)))
        #expect(shell.buttons.isEmpty)
    }

    @Test("An unknown hardware model has no frame; a model without a bundle resolves to none")
    func unknownModel() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }

        #expect(fixture.resolvers.frame(for: try Self.descriptor(model: "unknown")) == nil)
        let frame = try #require(fixture.resolvers.frame(for: try Self.descriptor(model: "iPhone99,9")))
        #expect(try await frame.resolveShell() == nil)
    }

    @Test("A Session connection resolves its frame from the live screen geometry")
    func sessionConnectionFrame() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let physical = try #require(fixture.resolvers.frame(for: try Self.descriptor(model: "iPhone18,1")))
        let generation = FakeGeneration(transport: .usb, lock: .unlocked, events: { _ in })
        let connection = Self.connection(generation: generation, resolver: physical.resolver)

        let frame = try #require(try await connection.resolveDeviceFrame())

        #expect(frame.screenGeometry == (try await connection.screenGeometry()))
        #expect(frame.frameSize == (try ScreenPixelSize(width: 872, height: 1816)))
        _ = await connection.shutdown()
    }

    @Test("A connection without a frame resolver answers nil")
    func connectionWithoutResolver() async throws {
        let generation = FakeGeneration(transport: .usb, lock: .unlocked, events: { _ in })
        let connection = Self.connection(generation: generation, resolver: nil)

        #expect(try await connection.resolveDeviceFrame() == nil)
        _ = await connection.shutdown()
    }

    private static func connection(
        generation: FakeGeneration,
        resolver: (any IOSDeviceFrameResolving)?
    ) -> IOSDeviceSessionConnection {
        IOSDeviceSessionConnection(
            deviceID: deviceID,
            udid: udid,
            generation: generation,
            lockSignals: IOSSignalBroadcast(),
            screenStream: IOSDeviceScreenStreamHub(
                generation: generation,
                deviceID: deviceID,
                marker: IOSDeviceMediaMarker(directory: nil, udid: udid),
                clock: ContinuousRuntimeClock(),
                screenGeometry: { try await IOSDeviceDisplayGeometry.resolve(generation: generation, deviceID: deviceID) }
            ),
            onShutdown: {},
            deviceFrameResolver: resolver
        )
    }
}

private struct StubFrameRenderer: IOSDeviceFrameRendering {
    func renderPDF(at url: URL, scale _: Double) throws -> IOSDeviceFrameRaster {
        IOSDeviceFrameRaster(
            png: Data("png".utf8),
            pixelSize: try ScreenPixelSize(width: 872, height: 1816)
        )
    }

    func composeNineSlice(_ composition: IOSDeviceFrameNineSliceComposition) throws -> IOSDeviceFrameRaster {
        IOSDeviceFrameRaster(png: Data("composed".utf8), pixelSize: composition.frameSize)
    }

    func rotate(_ raster: IOSDeviceFrameRaster, by _: IOSDeviceFrameRotation) throws -> IOSDeviceFrameRaster {
        raster
    }
}
