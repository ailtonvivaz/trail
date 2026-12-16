import Foundation
import Testing
import TrailRuntime
#if canImport(TrailMedia)
@testable import TrailMedia
#endif

@testable import TrailDaemon

@Suite("Capture package format", .timeLimit(.minutes(1)))
struct DaemonCaptureStoreTests {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Tests/Fixtures/trailcapture", isDirectory: true)

    @Test("Every published version stays readable: the v1 image fixture opens with its frame")
    func readsVersionOneFixture() throws {
        let package = Self.fixtures.appendingPathComponent("v1/image.trailcapture", isDirectory: true)
        let manifest = try DaemonCaptureStore.read(package)
        #expect(manifest.formatVersion == 1)
        #expect(manifest.kind == .image)
        #expect(manifest.device.name == "iPhone 17 Pro")
        #expect(manifest.app?.name == "Trail Sample")
        #expect(manifest.image?.file == "screen.png")
        #expect(manifest.preview?.look == "framed2D")
        #expect(manifest.displayName == "Trail Sample – iPhone 17 Pro")
        let art = try #require(DaemonCaptureStore.frameArt(manifest, folder: package))
        #expect(art.layers.map(\.role) == [.shellUnderlay])
        #expect(art.frameSize == (try ScreenPixelSize(width: 6, height: 10)))
    }

    @Test("An additive change keeps the version: unknown fields, looks and layer roles are ignored")
    func ignoresAdditiveFields() throws {
        let package = Self.fixtures.appendingPathComponent("v1/additive.trailcapture", isDirectory: true)
        let manifest = try DaemonCaptureStore.read(package)
        #expect(manifest.preview?.look == "someLookFromTheFuture")
        let art = try #require(DaemonCaptureStore.frameArt(manifest, folder: package))
        #expect(art.layers.map(\.role) == [.shellUnderlay])
    }

    @Test("A package from a newer format is refused with the Trail that wrote it")
    func refusesNewerFormat() throws {
        let root = try Self.temporaryDirectory()
        defer { Self.remove(root) }
        let package = root.appendingPathComponent("newer.trailcapture", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data("""
        {"formatVersion": 99, "writer": {"name": "Trail", "version": "9.0.0"}, "somethingNew": true}
        """.utf8).write(to: package.appendingPathComponent(DaemonCaptureFormat.manifestFilename))
        let error = try #require(throws: TrailError.self) { try DaemonCaptureStore.read(package) }
        #expect(error.code == .unsupportedCaptureFormat)
        #expect(error.message.contains("Trail 9.0.0"))
        #expect(error.details.contains(.init(key: "formatVersion", value: "99")))
    }

    @Test("A package whose id is not a ULID is refused, so it never names a folder outside the gallery")
    func refusesForgedID() throws {
        let root = try Self.temporaryDirectory()
        defer { Self.remove(root) }
        let package = root.appendingPathComponent("forged.trailcapture", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        var manifest = Self.manifest(id: "../../escape")
        manifest.title = nil
        try DaemonCaptureFormat.encoder().encode(manifest)
            .write(to: package.appendingPathComponent(DaemonCaptureFormat.manifestFilename))
        let error = try #require(throws: TrailError.self) { try DaemonCaptureStore.read(package) }
        #expect(error.code == .invalidArgument)
        let store = DaemonCaptureStore(directory: root, exportsDirectory: root)
        #expect(throws: TrailError.self) { try store.makeExportFolder("../../escape") }
    }

    @Test("A package naming a file outside itself is refused: relative escape, absolute path or symlink")
    func refusesFilesOutsidePackage() throws {
        let root = try Self.temporaryDirectory()
        defer { Self.remove(root) }
        let outside = root.appendingPathComponent("secret.png")
        try Data("secret".utf8).write(to: outside)
        for (index, file) in ["../secret.png", outside.path, "linked.png"].enumerated() {
            let package = root.appendingPathComponent("case\(index).trailcapture", isDirectory: true)
            try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: package.appendingPathComponent("linked.png"), withDestinationURL: outside)
            var manifest = Self.manifest(id: DaemonCaptureID.make(at: Date()))
            manifest.image = .init(file: file)
            try DaemonCaptureFormat.encoder().encode(manifest)
                .write(to: package.appendingPathComponent(DaemonCaptureFormat.manifestFilename))
            let error = try #require(throws: TrailError.self) { try DaemonCaptureStore.read(package) }
            #expect(error.code == .invalidArgument)
        }
    }

    @Test("A package holding a symlink is refused, even one no manifest field names")
    func refusesSymlinkedFolder() throws {
        let root = try Self.temporaryDirectory()
        defer { Self.remove(root) }
        let package = root.appendingPathComponent("linked.trailcapture", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: package.appendingPathComponent("QuickLook"),
            withDestinationURL: root
        )
        try DaemonCaptureFormat.encoder().encode(Self.manifest(id: DaemonCaptureID.make(at: Date())))
            .write(to: package.appendingPathComponent(DaemonCaptureFormat.manifestFilename))
        let error = try #require(throws: TrailError.self) { try DaemonCaptureStore.read(package) }
        #expect(error.code == .invalidArgument)
    }

    @Test("The gallery keeps one ULID-named package per Capture and exports outside it")
    func galleryRoundTrip() throws {
        let root = try Self.temporaryDirectory()
        defer { Self.remove(root) }
        let store = DaemonCaptureStore(
            directory: root.appendingPathComponent("captures", isDirectory: true),
            exportsDirectory: root.appendingPathComponent("capture-exports", isDirectory: true)
        )
        let (older, _) = try store.makePackage(createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        let (newer, folder) = try store.makePackage(createdAt: Date(timeIntervalSince1970: 1_800_000_001))
        #expect(folder.lastPathComponent == "\(newer).trailcapture")
        for id in [older, newer] {
            try store.write(Self.manifest(id: id))
        }
        let written = try String(contentsOf: folder.appendingPathComponent("manifest.json"), encoding: .utf8)
        #expect(written.contains("\"formatVersion\" : 1"))
        #expect(written.contains("08:00:00.482Z"))
        #expect(store.manifests().map(\.id) == [newer, older])

        let export = try store.makeExportFolder(newer)
        #expect(!export.path.hasPrefix(folder.path))
        try store.delete(newer)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(!FileManager.default.fileExists(atPath: export.path))
        #expect(store.manifests().map(\.id) == [older])
    }

    @Test("Ids are ULIDs: 26 characters, sorting by time, and never a path")
    func ids() {
        let first = DaemonCaptureID.make(at: Date(timeIntervalSince1970: 1_800_000_000))
        let second = DaemonCaptureID.make(at: Date(timeIntervalSince1970: 1_800_000_000.002))
        #expect(first.count == 26)
        #expect(first < second)
        #expect(DaemonCaptureID.isValid(first))
        #expect(!DaemonCaptureID.isValid("../" + first.dropFirst(3)))
        #expect(!DaemonCaptureID.isValid(first.lowercased()))
    }

    @Test("A video with no end, at rest, is interrupted")
    func interruptedVideo() throws {
        var manifest = Self.manifest(id: DaemonCaptureID.make(at: Date()), kind: .video)
        manifest.video = .init(timeline: "video/timeline.jsonl", endedAt: nil, durationNanoseconds: nil, segments: [])
        #expect(DaemonCaptureStatus(resting: manifest, directory: URL(fileURLWithPath: "/tmp")).phase == .interrupted)
        manifest.video?.endedAt = Date()
        #expect(DaemonCaptureStatus(resting: manifest, directory: URL(fileURLWithPath: "/tmp")).phase == .ready)
    }

    @Test("What a video lost is written in its manifest and told on the wire; one that lost nothing has no such field")
    func interruptions() throws {
        let root = try Self.temporaryDirectory()
        defer { Self.remove(root) }
        let store = DaemonCaptureStore(
            directory: root.appendingPathComponent("captures", isDirectory: true),
            exportsDirectory: root.appendingPathComponent("exports", isDirectory: true)
        )
        let (id, folder) = try store.makePackage(createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        var manifest = Self.manifest(id: id, kind: .video)
        manifest.video = .init(timeline: "video/timeline.jsonl", endedAt: nil, durationNanoseconds: nil, segments: [])
        try store.write(manifest)
        let file = folder.appendingPathComponent("manifest.json")
        #expect(try !String(contentsOf: file, encoding: .utf8).contains("interruptions"))
        #expect(try store.manifest(id)?.video == manifest.video)

        manifest.video?.interruptions = [
            .init(startNanoseconds: 2_000_000_000, durationNanoseconds: 3_200_000_000, code: "runner_unavailable"),
            .init(startNanoseconds: 10_000_000_000, durationNanoseconds: nil, code: "from_a_newer_trail"),
        ]
        try store.write(manifest)
        #expect(try store.manifest(id)?.video == manifest.video)
        let wire = try DaemonWireMapper.capture(DaemonCaptureStatus(resting: manifest, directory: folder))
        #expect(wire.video?.interruptions == [
            .init(startMilliseconds: 2_000, durationMilliseconds: 3_200, code: .runnerUnavailable),
            .init(startMilliseconds: 10_000, code: ._internal),
        ])
    }

    @Test("The name a copy takes: title, else app and device, never a date and never a path")
    func displayName() {
        var manifest = Self.manifest(id: DaemonCaptureID.make(at: Date()))
        #expect(manifest.displayName == "iPhone 17 Pro")
        manifest.app = .init(id: "app.example", name: "Example App", version: nil, build: nil)
        #expect(manifest.displayName == "Example App – iPhone 17 Pro")
        manifest.title = "Sign-in a/b: ok"
        #expect(manifest.displayName == "Sign-in a-b- ok")
    }

    @Test("The wire names a Capture by exactly one of an id and an absolute path")
    func wireReference() throws {
        #expect(try DaemonWireMapper.captureReference(captureID: "01M66EEAKTB3TXZXX72CD7QS49", path: nil) == .id("01M66EEAKTB3TXZXX72CD7QS49"))
        #expect(try DaemonWireMapper.captureReference(captureID: nil, path: "/tmp/a.trailcapture")
            == .path(URL(fileURLWithPath: "/tmp/a.trailcapture", isDirectory: true)))
        #expect(throws: TrailError.self) { try DaemonWireMapper.captureReference(captureID: nil, path: "relative.trailcapture") }
        #expect(throws: TrailError.self) { try DaemonWireMapper.captureReference(captureID: "x", path: "/tmp/a.trailcapture") }
        #expect(throws: TrailError.self) { try DaemonWireMapper.captureReference(captureID: nil, path: nil) }
    }

    #if canImport(TrailMedia)
    @Test("Without Xcode 27's model a foldable image leaves as its drawn preview; its video says why it cannot")
    @MainActor
    func foldWithoutModel() async throws {
        let root = try Self.temporaryDirectory()
        defer { Self.remove(root) }
        // An Xcode without the model, for this test only: the process environment is shared by
        // every test running in parallel.
        let noXcode = root.appendingPathComponent("NoXcode.app/Contents/Developer").path
        try await FoldModelLocator.$developerDirectoryOverride.withValue(noXcode) {
            try await exportsWithoutModel(root: root)
        }
    }

    @MainActor
    private func exportsWithoutModel(root: URL) async throws {
        let fixture = Self.fixtures.appendingPathComponent("v1/image.trailcapture", isDirectory: true)
        var manifest = try DaemonCaptureStore.read(fixture)
        manifest.device = .init(id: nil, platform: "ios", kind: "simulator", name: "iPhone Duo", os: "iOS 27.2", foldable: true)
        manifest.frame = nil
        manifest.preview = .init(file: "QuickLook/Preview.png", thumbnail: nil, look: "fold3D")

        let image = root.appendingPathComponent("image.png")
        let export = try await DaemonCaptureMedia.export(manifest, folder: fixture, options: .init(), to: image)
        #expect(export.width > 0)
        #expect(FileManager.default.fileExists(atPath: image.path))

        manifest.preview = nil
        let error = try await #require(throws: TrailError.self) {
            try await DaemonCaptureMedia.export(manifest, folder: fixture, options: .init(), to: root.appendingPathComponent("none.png"))
        }
        #expect(error.code == .capabilityUnavailable)
        #expect(error.details.contains(.init(key: "reason", value: "fold_model_missing")))
    }
    #endif

    @Test("A simulator's runtime reads as its system")
    func operatingSystem() {
        #expect(DaemonApplication.operatingSystem("com.apple.CoreSimulator.SimRuntime.iOS-27-2") == "iOS 27.2")
        #expect(DaemonApplication.operatingSystem("com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4") == "iOS 27.2")
        #expect(DaemonApplication.operatingSystem("Android 15") == "Android 15")
    }

    private static func manifest(id: String, kind: DaemonCaptureKind = .image) -> DaemonCaptureManifest {
        DaemonCaptureManifest(
            formatVersion: DaemonCaptureFormat.current,
            writer: .init(name: "Trail", version: "0.1.0", build: nil),
            id: id,
            kind: kind,
            title: nil,
            createdAt: Date(timeIntervalSince1970: 1_800_000_000.482),
            device: .init(id: nil, platform: "ios", kind: "simulator", name: "iPhone 17 Pro", os: "iOS 27.0", foldable: false),
            app: nil,
            screen: nil,
            image: kind == .image ? .init(file: "screen.png") : nil,
            video: nil,
            fold: nil,
            view: nil,
            frame: nil,
            preview: nil
        )
    }

    private static func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-capture-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func remove(_ url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            Issue.record("Temporary folder left: \(error)")
        }
    }
}
