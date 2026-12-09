import Foundation
import Testing
import TrailIOSDeviceFrame
import TrailRuntime

@Suite("Physical device type source (by hardware model)")
struct IOSModelDeviceTypeSourceTests {
    @Test("Picks the bundle whose modelIdentifier equals the ProductType, wherever it is listed")
    func matchesByModelIdentifier() async throws {
        let root = try Self.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.writeBundle("iPhone 16.simdevicetype", model: "iPhone17,3", chrome: "phone9", in: root)
        try Self.writeBundle("iPhone 17 Pro.simdevicetype", model: "iPhone18,1", chrome: "phone11", in: root)

        let source = IOSModelDeviceTypeSource(modelIdentifier: "iPhone18,1", directories: [root])
        let bundle = try #require(try await source.deviceType())

        #expect(bundle.bundleURL.lastPathComponent == "iPhone 17 Pro.simdevicetype")
    }

    @Test("No bundle for the model is no device type, and a model that differs by case does not match")
    func noMatch() async throws {
        let root = try Self.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.writeBundle("iPhone 17 Pro.simdevicetype", model: "iPhone18,1", chrome: "phone11", in: root)

        #expect(try await IOSModelDeviceTypeSource(modelIdentifier: "iPhone99,9", directories: [root]).deviceType() == nil)
        #expect(try await IOSModelDeviceTypeSource(modelIdentifier: "iphone18,1", directories: [root]).deviceType() == nil)
        #expect(try await IOSModelDeviceTypeSource(modelIdentifier: "iPhone18,1", directories: [root.appendingPathComponent("missing")]).deviceType() == nil)
    }

    @Test("A bundle with a malformed or missing profile.plist is skipped, not fatal")
    func malformedProfileIsSkipped() async throws {
        let root = try Self.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        // Sorts before the good one, so the scan must get past it.
        let broken = root.appendingPathComponent("A broken.simdevicetype/Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        try Data("not a plist".utf8).write(to: broken.appendingPathComponent("profile.plist"))
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("B empty.simdevicetype", isDirectory: true),
            withIntermediateDirectories: true
        )
        try Self.writeBundle("C iPhone.simdevicetype", model: "iPhone18,1", chrome: "phone11", in: root)

        let source = IOSModelDeviceTypeSource(modelIdentifier: "iPhone18,1", directories: [root])
        let bundle = try #require(try await source.deviceType())

        #expect(bundle.bundleURL.lastPathComponent == "C iPhone.simdevicetype")
    }

    @Test("The upright shell geometry comes from the bundle's first integrated display")
    func portraitGeometry() async throws {
        let root = try Self.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.writeBundle("iPhone 17 Pro.simdevicetype", model: "iPhone18,1", chrome: "phone11", in: root)

        let source = IOSModelDeviceTypeSource(modelIdentifier: "iPhone18,1", directories: [root])
        let geometry = try #require(try await source.portraitScreenGeometry())

        #expect(geometry.pixelSize == (try ScreenPixelSize(width: 1206, height: 2622)))
        #expect(geometry.scale == 3)
        #expect(geometry.viewportInScreenPoints == (try ScreenRect(x: 0, y: 0, width: 402, height: 874)))
    }

    static func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-ios-model-source-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    static func writeBundle(_ name: String, model: String, chrome: String, in root: URL) throws {
        let resources = root.appendingPathComponent("\(name)/Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let profile: [String: Any] = [
            "modelIdentifier": model,
            "chromeIdentifier": "com.apple.dt.devicekit.chrome.\(chrome)",
        ]
        let capabilities: [String: Any] = [
            "capabilities": [
                "displays": [
                    [
                        "displayType": "integrated", "width": 1206, "height": 2622, "scale": 3,
                        "screenID": 1, "chromeIdentifier": "com.apple.dt.devicekit.chrome.\(chrome)",
                    ],
                    ["displayType": "tvOut", "width": 720, "height": 480, "scale": 1, "screenID": 2],
                ],
            ],
        ]
        try PropertyListSerialization.data(fromPropertyList: profile, format: .xml, options: 0)
            .write(to: resources.appendingPathComponent("profile.plist"))
        try PropertyListSerialization.data(fromPropertyList: capabilities, format: .xml, options: 0)
            .write(to: resources.appendingPathComponent("capabilities.plist"))
    }
}
