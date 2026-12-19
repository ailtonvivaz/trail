import Foundation
import Testing
import TrailRuntime
#if canImport(TrailMedia)
@testable import TrailMedia
#endif

@testable import TrailDaemon

@Suite("Capture package format", .timeLimit(.minutes(1)))
struct DaemonCaptureStoreTests {
    @Test("audio interruptions cover the affected milliseconds without overlapping")
    func audioGapCoverage() throws {
        let gaps = try DaemonWireMapper.audioGaps([
            .init(startNanoseconds: 3_900_000, durationNanoseconds: 50_000),
            .init(startNanoseconds: 1_900_000, durationNanoseconds: 1_900_000),
            .init(startNanoseconds: 5_000_000, durationNanoseconds: 1_000_000)
        ])
        #expect(gaps.map(\.startMilliseconds) == [1, 5])
        #expect(gaps.map(\.durationMilliseconds) == [3, 1])
        #expect(throws: TrailError.self) {
            try DaemonWireMapper.audioGaps([.init(startNanoseconds: .max, durationNanoseconds: 1)])
        }
    }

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

    @Test("The audio file must belong to the package before reading or measuring it")
    func audioOutsidePackage() throws {
        let root = try Self.temporaryDirectory()
        defer { Self.remove(root) }
        let package = root.appendingPathComponent("sound.trailcapture", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        var manifest = Self.manifest(id: DaemonCaptureID.make(at: Date()), kind: .video)
        manifest.video = .init(
            timeline: "timeline.jsonl", endedAt: nil, durationNanoseconds: nil, segments: [],
            sound: .recorded(.init(
                file: "../audio.m4a", startNanoseconds: 0, codec: .aac, sampleRate: 48_000,
                channels: 1, byteCount: 32, durationNanoseconds: 1_000_000_000
            ))
        )
        try DaemonCaptureFormat.encoder().encode(manifest)
            .write(to: package.appendingPathComponent(DaemonCaptureFormat.manifestFilename))
        let error = try #require(throws: TrailError.self) { try DaemonCaptureStore.read(package) }
        #expect(error.code == .invalidArgument)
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

    @Test("A gallery folder cannot stand in for a different capture ID")
    func mismatchedGalleryID() throws {
        let root = try Self.temporaryDirectory()
        defer { Self.remove(root) }
        let store = DaemonCaptureStore(directory: root, exportsDirectory: root.appendingPathComponent("exports"))
        let (id, folder) = try store.makePackage(createdAt: Date())
        let other = Self.manifest(id: DaemonCaptureID.make(at: Date()))
        try DaemonCaptureFormat.encoder().encode(other)
            .write(to: folder.appendingPathComponent(DaemonCaptureFormat.manifestFilename))

        let error = try #require(throws: TrailError.self) { try store.manifest(id) }
        #expect(error.code == .invalidArgument)
        #expect(store.manifests() == [])
        // A standalone package can be named freely.
        #expect(try DaemonCaptureStore.read(folder).id == other.id)
    }

    @Test("A gallery entry must be the package itself")
    func linkedGalleryPackage() throws {
        let root = try Self.temporaryDirectory()
        defer { Self.remove(root) }
        let store = DaemonCaptureStore(
            directory: root.appendingPathComponent("captures"), exportsDirectory: root.appendingPathComponent("exports")
        )
        let (id, folder) = try store.makePackage(createdAt: Date())
        try store.write(Self.manifest(id: id))
        let external = root.appendingPathComponent("copy.trailcapture")
        try FileManager.default.moveItem(at: folder, to: external)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: external)

        let error = try #require(throws: TrailError.self) { try store.manifest(id) }
        #expect(error.code == .invalidArgument)
        #expect(store.manifests() == [])
    }

    @Test("A different file at the export path never becomes the result of an earlier render")
    func replacedExport() throws {
        let root = try Self.temporaryDirectory()
        defer { Self.remove(root) }
        let store = DaemonCaptureStore(directory: root, exportsDirectory: root.appendingPathComponent("exports"))
        let (id, folder) = try store.makePackage(createdAt: Date())
        let capture = DaemonCaptureStatus(resting: Self.manifest(id: id), directory: folder)
        var history = DaemonCaptureExports(store: store)
        let job = try history.begin(capture, exportID: nil)
        let file = job.folder.appendingPathComponent("Example.png")
        try Data([42]).write(to: file)
        let result = DaemonCaptureExport(
            captureID: id, kind: .image, file: file, width: 1, height: 1, byteCount: 1,
            codec: nil, durationNanoseconds: nil, frames: nil, exportID: job.exportID
        )
        try history.finish(job, result: result)
        try FileManager.default.moveItem(at: file, to: root.appendingPathComponent("original.png"))
        try Data([24]).write(to: file)

        let reopened = DaemonCaptureExports(store: store)
        let receipt = try #require(reopened.includingExports(capture).exports?.first)
        #expect(receipt.phase == .unavailable)
        #expect(receipt.result == nil)
        #expect(receipt.progress == nil)
    }

    @Test("A render whose file cannot be confirmed ends with a failed receipt, not a render left open")
    func unconfirmedExport() throws {
        let root = try Self.temporaryDirectory()
        defer { Self.remove(root) }
        let store = DaemonCaptureStore(directory: root, exportsDirectory: root.appendingPathComponent("exports"))
        let (id, folder) = try store.makePackage(createdAt: Date())
        let capture = DaemonCaptureStatus(resting: Self.manifest(id: id), directory: folder)
        var history = DaemonCaptureExports(store: store)
        let job = try history.begin(capture, exportID: nil)
        let missing = DaemonCaptureExport(
            captureID: id, kind: .image, file: job.folder.appendingPathComponent("Example.png"), width: 1, height: 1,
            byteCount: 1, codec: nil, durationNanoseconds: nil, frames: nil, exportID: job.exportID
        )

        let error = try #require(throws: TrailError.self) { try history.finish(job, result: missing) }
        #expect(error.code == .internal)
        #expect(!history.isExporting(id))
        let receipt = try #require(DaemonCaptureExports(store: store).includingExports(capture).exports?.first)
        #expect(receipt.exportID == job.exportID)
        #expect(receipt.phase == .failed)
        #expect(receipt.result == nil)
    }

    @Test("A replacement package at the original path cannot inherit an active export")
    func replacedExportSource() throws {
        let root = try Self.temporaryDirectory()
        defer { Self.remove(root) }
        let store = DaemonCaptureStore(directory: root, exportsDirectory: root.appendingPathComponent("exports"))
        let (id, folder) = try store.makePackage(createdAt: Date())
        let capture = DaemonCaptureStatus(resting: Self.manifest(id: id), directory: folder)
        var history = DaemonCaptureExports(store: store)
        let job = try history.begin(capture, exportID: nil)
        let file = job.folder.appendingPathComponent("Example.png")
        try Data([42]).write(to: file)
        let result = DaemonCaptureExport(
            captureID: id, kind: .image, file: file, width: 1, height: 1, byteCount: 1,
            codec: nil, durationNanoseconds: nil, frames: nil, exportID: job.exportID
        )
        try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent("original.trailcapture"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)

        #expect(history.includingExports(capture).exports == nil)
        let error = try #require(throws: TrailError.self) { try history.finish(job, result: result) }
        #expect(error.code == .internal)
        #expect(!history.isExporting(id))
        #expect(DaemonCaptureExports(store: store).includingExports(capture).exports == nil)
    }

    @Test("An export survives a lost reply, belongs to its original package and never reports a moved file")
    func exportReceipt() throws {
        let root = try Self.temporaryDirectory()
        defer { Self.remove(root) }
        let store = DaemonCaptureStore(directory: root, exportsDirectory: root.appendingPathComponent("exports"))
        let (id, folder) = try store.makePackage(createdAt: Date())
        let capture = DaemonCaptureStatus(resting: Self.manifest(id: id), directory: folder)
        let copy = DaemonCaptureStatus(resting: capture.manifest, directory: root.appendingPathComponent("copy.trailcapture"))
        let exportID = UUID().uuidString
        var history = DaemonCaptureExports(store: store)
        let job = try history.begin(capture, exportID: exportID)
        let file = job.folder.appendingPathComponent("Example.png")
        try Data([42]).write(to: file)
        let result = DaemonCaptureExport(
            captureID: id, kind: .image, file: file, width: 1, height: 1, byteCount: 1,
            codec: nil, durationNanoseconds: nil, frames: nil, exportID: exportID
        )
        try history.finish(job, result: result)

        let reopened = DaemonCaptureExports(store: store)
        let receipt = try #require(reopened.includingExports(capture).exports?.first)
        #expect(receipt.phase == .completed)
        #expect(receipt.result == result)
        try FileManager.default.moveItem(at: folder, to: copy.directory)
        #expect(reopened.includingExports(copy).exports == nil)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        #expect(reopened.includingExports(capture).exports == nil)
        try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent("replacement.trailcapture"))
        try FileManager.default.moveItem(at: copy.directory, to: folder)
        try FileManager.default.moveItem(at: job.folder, to: root.appendingPathComponent("moved"))
        let unavailable = try #require(reopened.includingExports(capture).exports?.first)
        #expect(unavailable.phase == .unavailable)
        #expect(unavailable.result == nil)
        #expect(throws: DaemonCaptureExports.duplicate) {
            try history.begin(capture, exportID: exportID.lowercased())
        }
    }

    @Test("An interrupted export is terminal even if its writer later returns a file")
    func interruptedExportCannotBeCompleted() throws {
        let root = try Self.temporaryDirectory()
        defer { Self.remove(root) }
        let store = DaemonCaptureStore(directory: root, exportsDirectory: root.appendingPathComponent("exports"))
        let (id, folder) = try store.makePackage(createdAt: Date())
        let capture = DaemonCaptureStatus(resting: Self.manifest(id: id, kind: .video), directory: folder)
        var history = DaemonCaptureExports(store: store)
        let job = try history.begin(capture, exportID: nil)
        job.report(0.80)
        try history.finish(job, result: nil, interrupted: true)
        let file = job.folder.appendingPathComponent("Example.mp4")
        try Data([42]).write(to: file)
        let late = DaemonCaptureExport(
            captureID: id, kind: .video, file: file, width: 1, height: 1, byteCount: 1,
            codec: nil, durationNanoseconds: nil, frames: nil, exportID: job.exportID
        )
        #expect(throws: TrailError.self) { try history.finish(job, result: late) }
        #expect(!history.isExporting(id))
        let reopened = DaemonCaptureExports(store: store)
        let receipt = try #require(reopened.includingExports(capture).exports?.first)
        #expect(receipt.phase == .interrupted)
        #expect(receipt.result == nil)
    }

    @Test("Progress is monotonic, a pending file never counts as complete and an export ID is reserved once")
    func exportInProgress() throws {
        let root = try Self.temporaryDirectory()
        defer { Self.remove(root) }
        let store = DaemonCaptureStore(directory: root, exportsDirectory: root.appendingPathComponent("exports"))
        let (id, folder) = try store.makePackage(createdAt: Date())
        let capture = DaemonCaptureStatus(resting: Self.manifest(id: id, kind: .video), directory: folder)
        var history = DaemonCaptureExports(store: store)
        let job = try history.begin(capture, exportID: nil)
        job.report(0.62)
        job.report(0.10)
        #expect(history.includingExports(capture).exports?.first?.progress == 62)
        job.report(1)
        #expect(history.includingExports(capture).exports?.first?.progress == 99)
        #expect(throws: DaemonCaptureExports.duplicate) { try history.begin(capture, exportID: job.exportID) }
        try Data([1]).write(to: job.folder.appendingPathComponent("partial.mp4"))
        let interrupted = try #require(DaemonCaptureExports(store: store).includingExports(capture).exports?.first)
        #expect(interrupted.phase == .interrupted)
        #expect(interrupted.result == nil)
        try history.finish(job, result: nil)
        #expect(history.includingExports(capture).exports?.first?.phase == .failed)
    }

    @Test("Finishing other attempts neither evicts a live export nor permits reuse of an older export folder")
    func exportRetention() throws {
        let root = try Self.temporaryDirectory()
        defer { Self.remove(root) }
        let store = DaemonCaptureStore(directory: root, exportsDirectory: root.appendingPathComponent("exports"))
        let (id, folder) = try store.makePackage(createdAt: Date())
        let capture = DaemonCaptureStatus(resting: Self.manifest(id: id), directory: folder)
        var history = DaemonCaptureExports(store: store)
        let live = try history.begin(capture, exportID: nil)
        var finished: [String] = []
        for _ in 0...DaemonCaptureExports.recentLimit {
            let job = try history.begin(capture, exportID: nil)
            try history.finish(job, result: nil)
            finished.append(job.exportID)
        }
        let receipts = try #require(history.includingExports(capture).exports)
        #expect(receipts.filter { $0.phase == .rendering }.map(\.exportID) == [live.exportID])
        #expect(receipts.filter { $0.phase == .failed }.map(\.exportID) == Array(finished.dropFirst().reversed()))
        #expect(throws: DaemonCaptureExports.duplicate) { try history.begin(capture, exportID: finished[0]) }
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

    @Test("Pause options are the ones original timing would ignore; compact alone is not one")
    func pauseOptions() {
        let plain = DaemonCaptureExportOptions()
        #expect(!plain.hasPauseOptions && !plain.hasVideoEdits)

        var compact = plain
        compact.compact = true
        #expect(compact.hasVideoEdits && !compact.hasPauseOptions)

        var smart = plain
        smart.mode = .smart
        #expect(smart.hasVideoEdits && !smart.hasPauseOptions)

        let edits: [(String, (inout DaemonCaptureExportOptions) -> Void)] = [
            ("confirmedPauses", { $0.confirmedPauses = [2_000_000_000 ..< 5_000_000_000] }),
            ("restored", { $0.restored = [3_000_000_000 ..< 4_000_000_000] }),
            ("failures", { $0.failures = [6_000_000_000] }),
            ("minimumPause", { $0.minimumPause = 1_000_000_000 }),
            ("context", { $0.context = 250_000_000 }),
            ("beforeFailure", { $0.beforeFailure = 2_000_000_000 }),
            ("sensitivity", { $0.sensitivity = .strict }),
        ]
        for (name, edit) in edits {
            var options = plain
            edit(&options)
            #expect(options.hasPauseOptions, "\(name)")
            #expect(options.hasVideoEdits, "\(name)")
        }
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
    @Test("An unreadable sound track cannot silently disappear from a compact movie", arguments: [false, true])
    func unreadableAudio(framed: Bool) async throws {
        let root = try Self.temporaryDirectory()
        defer { Self.remove(root) }
        let file = root.appendingPathComponent("segment.mp4")
        try await PlainExportFixture.writeSegment(to: file, times: [0, 0.5], seconds: 1)
        let original = try Data(contentsOf: file)
        let broken = Data(repeating: 0, count: 128)
        try broken.write(to: root.appendingPathComponent("audio.m4a"))
        try Data().write(to: root.appendingPathComponent("timeline.jsonl"))
        let size = try ScreenPixelSize(width: 160, height: 320)
        var manifest = Self.manifest(id: DaemonCaptureID.make(at: Date()), kind: .video)
        manifest.video = .init(
            timeline: "timeline.jsonl", endedAt: Date(), durationNanoseconds: 1_000_000_000,
            segments: [.init(
                panel: "panel-0", file: "segment.mp4", pixelSize: size, codec: "h264", startNanoseconds: 0,
                frames: 2, skippedFrames: 0, byteCount: UInt64(original.count)
            )],
            sound: .recorded(.init(
                file: "audio.m4a", startNanoseconds: 0, codec: .aac, sampleRate: 48_000,
                channels: 1, byteCount: UInt64(broken.count), durationNanoseconds: 1_000_000_000
            ))
        )
        manifest.frame = .init(
            size: size, screenRect: try ScreenRect(x: 0, y: 0, width: 160, height: 320),
            cornerRadii: try .init(topLeft: 0, topRight: 0, bottomRight: 0, bottomLeft: 0),
            contentRotation: 0, layers: []
        )
        do {
            _ = try await DaemonCaptureMedia.export(
                manifest, folder: root, options: .init(framed: framed, codec: .h264, compact: true),
                to: root.appendingPathComponent("out.mp4")
            )
            Issue.record("The export dropped the sound")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
            #expect(error.details == [.init(key: "reason", value: "audio_unavailable")])
        }
        #expect(try Data(contentsOf: file) == original)
        #expect(try Data(contentsOf: root.appendingPathComponent("audio.m4a")) == broken)
    }

    @Test("The size comparison counts distinct media on disk and excludes timeline and preview bytes")
    func measureExport() throws {
        let root = try Self.temporaryDirectory()
        defer { Self.remove(root) }
        for (name, count) in [("segment.mp4", 60), ("audio.m4a", 16), ("timeline.jsonl", 100), ("preview.png", 40), ("out.mp4", 52)] {
            try Data(repeating: 1, count: count).write(to: root.appendingPathComponent(name))
        }
        let size = try ScreenPixelSize(width: 160, height: 320)
        let video = DaemonCaptureManifest.Video(
            timeline: "timeline.jsonl", endedAt: Date(), durationNanoseconds: 1_000_000_000,
            segments: ["segment.mp4", "./segment.mp4"].map {
                .init(
                    panel: "panel-0", file: $0, pixelSize: size, codec: "h264", startNanoseconds: 0,
                    frames: 1, skippedFrames: 0, byteCount: 99
                )
            },
            sound: .recorded(.init(
                file: "audio.m4a", startNanoseconds: 0, codec: .aac, sampleRate: 48_000,
                channels: 1, byteCount: 99, durationNanoseconds: 1_000_000_000
            ))
        )
        let file = root.appendingPathComponent("out.mp4")
        var result = DaemonCaptureExport(
            captureID: "example", kind: .video, file: file, width: 160, height: 320,
            byteCount: 52, codec: .hevc, durationNanoseconds: 1_000_000_000, frames: 1
        )
        DaemonCaptureMedia.measure(&result, video: video, folder: root)
        #expect(result.sourceByteCount == 76)
        #expect(result.sourceDurationNanoseconds == 1_000_000_000)
        let allocation = try file.resourceValues(forKeys: [.fileAllocatedSizeKey]).fileAllocatedSize
        #expect(result.allocatedByteCount == allocation.flatMap(UInt64.init(exactly:)))
        try FileManager.default.removeItem(at: root.appendingPathComponent("audio.m4a"))
        DaemonCaptureMedia.measure(&result, video: video, folder: root)
        #expect(result.sourceByteCount == nil)
        #expect(result.byteCount == 52)
    }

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
