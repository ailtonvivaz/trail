import Foundation
import Testing
import TrailRuntime

@testable import TrailIOSDevice

@Suite("iOS artifact reader", .timeLimit(.minutes(1)))
struct IOSDeviceArtifactReaderTests {
    private static func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-artifact-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func infoPlist(identifier: String, executable: String? = nil, padding: Int = 0) throws -> Data {
        var object: [String: Any] = ["CFBundleIdentifier": identifier, "CFBundleSupportedPlatforms": ["iPhoneOS"]]
        if let executable { object["CFBundleExecutable"] = executable }
        if padding > 0 { object["Padding"] = String(repeating: "x", count: padding) }
        return try PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0)
    }

    private static func reason(_ error: any Error) -> String? {
        (error as? TrailError)?.details.first { $0.key == "reason" }?.value
    }

    /// Zips `root/Payload` into `root/App.ipa` with the system `zip`.
    private static func zip(_ root: URL) throws -> URL {
        let ipa = root.appendingPathComponent("App.ipa")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = root
        process.arguments = ["-q", "-r", ipa.path, "Payload"]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return ipa
    }

    @Test("Reason values are the names the simulator and the Desktop use")
    func reasonNames() throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let text = root.appendingPathComponent("notes.txt")
        try Data("x".utf8).write(to: text)
        do {
            _ = try IOSDeviceArtifactReader.read(at: text)
            Issue.record("expected a rejection")
        } catch { #expect(Self.reason(error) == "unsupported_artifact") }
        do {
            _ = try IOSDeviceArtifactReader.read(at: root.appendingPathComponent("missing.ipa"))
            Issue.record("expected a rejection")
        } catch { #expect(Self.reason(error) == "artifact_missing") }
        let corrupt = root.appendingPathComponent("corrupt.ipa")
        try Data("not a zip".utf8).write(to: corrupt)
        do {
            _ = try IOSDeviceArtifactReader.read(at: corrupt)
            Issue.record("expected a rejection")
        } catch { #expect(Self.reason(error) == "unreadable_archive") }
    }

    @Test("A CFBundleExecutable that climbs out of the .app is not read")
    func executableOutsideBundle() throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Example.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try Data("outside".utf8).write(to: root.appendingPathComponent("secret"))
        try Self.infoPlist(identifier: "com.example", executable: "../secret").write(to: app.appendingPathComponent("Info.plist"))
        #expect(try IOSDeviceArtifactReader.read(at: app).artifact.executableHeader == nil)

        try Data("inside".utf8).write(to: app.appendingPathComponent("Example"))
        try Self.infoPlist(identifier: "com.example", executable: "Example").write(to: app.appendingPathComponent("Info.plist"))
        #expect(try IOSDeviceArtifactReader.read(at: app).artifact.executableHeader == Data("inside".utf8))
    }

    @Test("A symlinked executable that leaves the .app is not read")
    func executableSymlinkEscape() throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Example.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try Data("outside".utf8).write(to: root.appendingPathComponent("secret"))
        try FileManager.default.createSymbolicLink(
            at: app.appendingPathComponent("Example"), withDestinationURL: root.appendingPathComponent("secret"))
        try Self.infoPlist(identifier: "com.example", executable: "Example").write(to: app.appendingPathComponent("Info.plist"))
        #expect(try IOSDeviceArtifactReader.read(at: app).artifact.executableHeader == nil)
    }

    @Test("Member names are escaped so unzip matches exactly one entry")
    func memberEscaping() {
        #expect(IOSDeviceArtifactReader.member("Payload/App[1].app/Info.plist") == "Payload/App\\[1\\].app/Info.plist")
        #expect(IOSDeviceArtifactReader.member("a*b?c\\d") == "a\\*b\\?c\\\\d")
        #expect(IOSDeviceArtifactReader.member("plain") == "plain")
    }

    @Test("An app folder named with wildcard characters reads its own Info.plist, not a lookalike")
    func wildcardNamedApp() throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        // "A[b]" sorts before "Ab" (0x5B < 0x62), so the bracketed folder is the one the reader picks; unescaped, its pattern also matches the decoy.
        for (name, identifier) in [("A[b].app", "com.example.real"), ("Ab.app", "com.example.decoy")] {
            let app = root.appendingPathComponent("Payload/\(name)", isDirectory: true)
            try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
            try Self.infoPlist(identifier: identifier).write(to: app.appendingPathComponent("Info.plist"))
        }
        let info = try IOSDeviceArtifactReader.read(at: try Self.zip(root))
        #expect(info.bundleIdentifier == "com.example.real")
    }

    @Test("unzip output past the ceiling is refused, not buffered")
    func outputCeiling() throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Payload/Big.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try Self.infoPlist(identifier: "com.example", padding: 200_000).write(to: app.appendingPathComponent("Info.plist"))
        let ipa = try Self.zip(root)
        #expect(throws: TrailError.self) {
            try IOSDeviceArtifactReader.unzip(["-p", ipa.path, "Payload/Big.app/Info.plist"], maximumBytes: 1_000)
        }
        let whole = try IOSDeviceArtifactReader.unzip(
            ["-p", ipa.path, "Payload/Big.app/Info.plist"], maximumBytes: 1_000_000)
        #expect(whole.count > 200_000)
    }
}
