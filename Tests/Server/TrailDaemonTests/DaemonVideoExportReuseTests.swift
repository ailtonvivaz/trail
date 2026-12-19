#if canImport(TrailMedia)
import Foundation
import Testing
import TrailRuntime
@testable import TrailDaemon

@Suite("DaemonVideoExportReuse")
struct DaemonVideoExportReuseTests {
    @Test("A repeated gallery export returns its complete result", arguments: [
        DaemonCaptureExportOptions(mode: .smart),
        .init(mode: .accelerated),
        .init(mode: .highlights),
        .init(compact: true),
    ])
    func repeated(options: DaemonCaptureExportOptions) throws {
        let video = try Fixture(options: options)
        #expect(video.recalled(options) == video.result)
        #expect(video.request(.init()) == nil)
    }

    @Test("A change of rendering, timing or evidence protection needs a new export")
    func changedOptions() throws {
        let video = try Fixture()
        let changes: [DaemonCaptureExportOptions] = [
            .init(framed: false, mode: .smart), .init(codec: .h264, mode: .smart),
            .init(captions: false, mode: .smart), .init(mode: .smart, compact: true),
            .init(mode: .smart, sensitivity: .strict), .init(mode: .smart, restored: [0..<1_000_000]),
            .init(mode: .smart, failures: [500_000_000]), .init(mode: .accelerated),
        ]
        for options in changes {
            #expect(video.recalled(options) == nil)
        }
        #expect(video.recalled() == video.result)
    }

    @Test("Only a finished video in its own gallery package can share a result")
    func eligibility() throws {
        let video = try Fixture()
        let external = video.root.appendingPathComponent(video.folder.lastPathComponent)
        try FileManager.default.copyItem(at: video.folder, to: external)
        #expect(video.request(status: .init(resting: video.manifest, directory: external)) == nil)
        #expect(video.request(status: .init(manifest: video.manifest, phase: .recording, directory: video.folder)) == nil)
        var unfinished = video.manifest
        unfinished.video?.endedAt = nil
        #expect(video.request(status: .init(resting: unfinished, directory: video.folder)) == nil)
        var multiple = video.manifest
        multiple.video?.segments.append(.init(
            panel: "panel-1", file: "segment.mp4", pixelSize: try ScreenPixelSize(width: 64, height: 64),
            codec: "h264", startNanoseconds: 0, frames: 2, skippedFrames: 0, byteCount: UInt64(Fixture.bytes.count)
        ))
        #expect(video.request(status: .init(resting: multiple, directory: video.folder)) == nil)
    }

    @Test("Replacing an input with the same number of bytes invalidates the result", arguments: [
        "segment.mp4", "timeline.jsonl", "frame.png", "audio.m4a",
    ])
    func changedInput(name: String) throws {
        let video = try Fixture()
        let file = video.folder.appendingPathComponent(name)
        try Data([4, 3, 2, 1]).write(to: file, options: .atomic)
        #expect(video.recalled() == nil)
        try FileManager.default.removeItem(at: file)
        #expect(video.request() == nil)
    }

    @Test("A same-length change to the manifest invalidates the result")
    func changedManifest() throws {
        let video = try Fixture()
        var changed = video.manifest
        changed.title = "Test"
        try video.store.write(changed)
        let status = DaemonCaptureStatus(resting: try DaemonCaptureStore.read(video.folder), directory: video.folder)
        #expect(video.recalled(status: status) == nil)
    }

    @Test("An in-place rewrite can preserve the file identity and length")
    func inPlaceChange() throws {
        let video = try Fixture()
        let file = video.folder.appendingPathComponent("timeline.jsonl")
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data([9]))
        try handle.close()
        // Make this deterministic even on volumes with coarse timestamp precision.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: file.path)
        #expect(video.recalled() == nil)
    }

    @Test("A removed or replaced destination cannot be delivered again", arguments: [false, true])
    func staleOutput(replace: Bool) throws {
        let video = try Fixture()
        let file = video.result.file
        if replace {
            try Data([4, 3, 2, 1]).write(to: file, options: .atomic)
        } else {
            try FileManager.default.removeItem(at: file)
        }
        #expect(video.recalled() == nil)
    }

    @Test("A symlink to the same bytes cannot substitute for the source or destination", arguments: [false, true])
    func linkedFile(destination: Bool) throws {
        let video = try Fixture()
        let file = destination ? video.result.file : video.folder.appendingPathComponent("segment.mp4")
        let moved = video.root.appendingPathComponent("moved.mp4")
        try FileManager.default.moveItem(at: file, to: moved)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: moved)
        if !destination { #expect(video.request() == nil) }
        #expect(video.recalled() == nil)
        #expect(try Data(contentsOf: moved) == Fixture.bytes)
    }

    @Test("A moved directory reached by symlink invalidates the result", arguments: [false, true])
    func linkedFolder(destination: Bool) throws {
        let video = try Fixture()
        let folder = destination ? video.result.file.deletingLastPathComponent() : video.folder
        let moved = video.root.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: folder, to: moved)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: moved)
        #expect(video.recalled() == nil)
    }

    @Test("Forgetting one capture drops only its reference and leaves both files intact")
    func forget() throws {
        let video = try Fixture()
        video.reuse.forget(DaemonCaptureID.make(at: Date()))
        #expect(video.recalled() == video.result)
        video.reuse.forget(video.manifest.id)
        #expect(video.recalled() == nil)
        #expect(try Data(contentsOf: video.result.file) == Fixture.bytes)
        #expect(try Data(contentsOf: video.folder.appendingPathComponent("segment.mp4")) == Fixture.bytes)
    }

    /// Only file identity and metadata matter here. No decoding or encoding is needed.
    private final class Fixture {
        static let bytes = Data([1, 2, 3, 4])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store: DaemonCaptureStore
        let folder: URL
        let manifest: DaemonCaptureManifest
        let result: DaemonCaptureExport
        var reuse = DaemonVideoExportReuse()

        init(options: DaemonCaptureExportOptions = .init(mode: .smart)) throws {
            store = DaemonCaptureStore(
                directory: root.appendingPathComponent("gallery"), exportsDirectory: root.appendingPathComponent("exports")
            )
            let date = Date(timeIntervalSince1970: 1_800_000_000)
            let (id, package) = try store.makePackage(createdAt: date)
            folder = package
            for name in ["segment.mp4", "timeline.jsonl", "frame.png", "audio.m4a"] {
                try Self.bytes.write(to: package.appendingPathComponent(name))
            }
            let size = try ScreenPixelSize(width: 64, height: 64)
            let rect = try ScreenRect(x: 0, y: 0, width: 64, height: 64)
            let count = UInt64(Self.bytes.count)
            let duration: UInt64 = 1_000_000_000
            manifest = DaemonCaptureManifest(
                formatVersion: DaemonCaptureFormat.current, writer: .current, id: id, kind: .video,
                title: "Demo", createdAt: date, device: .init(id: nil, platform: "ios", kind: "simulator", foldable: false),
                screen: nil, video: .init(
                    timeline: "timeline.jsonl", endedAt: date.addingTimeInterval(1), durationNanoseconds: duration,
                    segments: [.init(panel: "panel-0", file: "segment.mp4", pixelSize: size, codec: "h264",
                                     startNanoseconds: 0, frames: 2, skippedFrames: 0, byteCount: count)],
                    sound: .recorded(.init(file: "audio.m4a", startNanoseconds: 0, codec: .aac, sampleRate: 48_000,
                                           channels: 1, byteCount: count, durationNanoseconds: duration))
                ), frame: .init(
                    size: size, screenRect: rect, cornerRadii: try .init(topLeft: 0, topRight: 0, bottomRight: 0, bottomLeft: 0),
                    contentRotation: 0, layers: [.init(role: "shell_underlay", maskPolarity: nil, file: "frame.png",
                                                        source: rect, destination: rect)]
                )
            )
            try store.write(manifest)
            let output = try store.makeExportFolder(id).appendingPathComponent("Demo.mp4")
            try Self.bytes.write(to: output)
            result = DaemonCaptureExport(
                captureID: id, kind: .video, file: output, width: 64, height: 64, byteCount: count,
                codec: options.codec, durationNanoseconds: duration, frames: 2, edits: [],
                sourceByteCount: count * 2, sourceDurationNanoseconds: duration
            )
            let key = try #require(request(options))
            reuse.remember(result, for: key)
            try #require(recalled(options) == result)
        }

        func request(
            _ options: DaemonCaptureExportOptions = .init(mode: .smart), status: DaemonCaptureStatus? = nil
        ) -> DaemonVideoExportReuse.Request? {
            DaemonVideoExportReuse.request(
                for: status ?? .init(resting: manifest, directory: folder), options: options, store: store
            )
        }

        func recalled(
            _ options: DaemonCaptureExportOptions = .init(mode: .smart), status: DaemonCaptureStatus? = nil
        ) -> DaemonCaptureExport? {
            guard let key = request(options, status: status) else { return nil }
            return reuse.existing(key)
        }

        deinit {
            do {
                try FileManager.default.removeItem(at: root)
            } catch {
                Issue.record("Could not remove the temporary gallery: \(error)")
            }
        }
    }
}
#endif
