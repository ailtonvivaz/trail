import Foundation
import Testing
import TrailVideoTiming
import TrailAPITypes
import TrailRuntime
@testable import TrailDaemon

@Suite("Daemon capture captions wire")
struct DaemonCaptureCaptionsWireTests {
    @Test("an export carries the reader's speech unless it asks not to")
    func exportOption() throws {
        let unset = try DaemonWireMapper.captureExportOptions(.init(captureId: "01J0000000000000000000000A"))
        #expect(unset.captions)
        let off = try DaemonWireMapper.captureExportOptions(.init(captureId: "01J0000000000000000000000A", captions: false))
        #expect(!off.captions)
    }

    @Test("a video export says whether it carries captions; an image says nothing")
    func exportResult() throws {
        let video = DaemonCaptureExport(
            captureID: "01J0000000000000000000000A", kind: .video, file: URL(fileURLWithPath: "/tmp/a.mp4"),
            width: 1, height: 1, byteCount: 1, codec: .hevc, durationNanoseconds: 1, frames: nil, captions: true
        )
        #expect(try DaemonWireMapper.captureExport(video).captions == true)
        let image = DaemonCaptureExport(
            captureID: "01J0000000000000000000000B", kind: .image, file: URL(fileURLWithPath: "/tmp/b.png"),
            width: 1, height: 1, byteCount: 1, codec: nil, durationNanoseconds: nil, frames: nil
        )
        #expect(try DaemonWireMapper.captureExport(image).captions == nil)
    }

    @Test("a video keeps what the reader said in its manifest and serves it with the Capture, in milliseconds")
    func videoCaptions() throws {
        var manifest = DaemonCaptureManifest(
            formatVersion: DaemonCaptureFormat.current,
            writer: .init(name: "Trail", version: "0.1.0", build: nil),
            id: "01J0000000000000000000000A",
            kind: .video,
            title: nil,
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            device: .init(id: nil, platform: "ios", kind: "simulator", name: "iPhone 17 Pro", os: "iOS 27.0", foldable: false),
            app: nil, screen: nil, image: nil, video: nil, fold: nil, view: nil, frame: nil, preview: nil
        )
        manifest.video = .init(timeline: "video/timeline.jsonl", endedAt: Date(), durationNanoseconds: 4_000_000_000, segments: [])
        manifest.video?.captions = [
            ScreenVideoCaption(text: "OK, Botão", start: 1_000_000_000, end: 2_500_000_000),
            ScreenVideoCaption(text: "Ajustes, Título", start: 3_000_000_000, end: 3_500_000_000, wholeEnd: 4_200_000_000),
        ]
        let stored = try JSONDecoder().decode(DaemonCaptureManifest.self, from: JSONEncoder().encode(manifest))
        #expect(stored.video?.captions == manifest.video?.captions)

        let wire = try DaemonWireMapper.capture(DaemonCaptureStatus(resting: stored, directory: URL(fileURLWithPath: "/tmp")))
        let captions = try #require(wire.video?.captions)
        #expect(captions.map(\.text) == ["OK, Botão", "Ajustes, Título"])
        #expect(captions.map(\.startMilliseconds) == [1_000, 3_000])
        #expect(captions.map(\.endMilliseconds) == [2_500, 3_500])
        #expect(captions.map(\.wholeEndMilliseconds) == [nil, 4_200])

        manifest.video?.captions = nil
        #expect(try DaemonWireMapper.capture(DaemonCaptureStatus(resting: manifest, directory: URL(fileURLWithPath: "/tmp"))).video?.captions == nil)
    }

    @Test("an export skips pauses unless it asks to keep them or speed them up")
    func pausesOption() throws {
        let id = "01J0000000000000000000000A"
        #expect(try DaemonWireMapper.captureExportOptions(.init(captureId: id)).pauses == .skip)
        #expect(try DaemonWireMapper.captureExportOptions(.init(captureId: id, pauses: .skip)).pauses == .skip)
        #expect(try DaemonWireMapper.captureExportOptions(.init(captureId: id, pauses: .keep)).pauses == .keep)
        #expect(try DaemonWireMapper.captureExportOptions(.init(captureId: id, pauses: .speedUp)).pauses == .speedUp)
    }

    @Test("a video keeps its still stretches in its manifest and serves them in milliseconds")
    func stillStretches() throws {
        var manifest = DaemonCaptureManifest(
            formatVersion: DaemonCaptureFormat.current,
            writer: .init(name: "Trail", version: "0.1.0", build: nil),
            id: "01J0000000000000000000000A",
            kind: .video,
            title: nil,
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            device: .init(id: nil, platform: "ios", kind: "simulator", name: "iPhone 17 Pro", os: "iOS 27.0", foldable: false),
            app: nil, screen: nil, image: nil, video: nil, fold: nil, view: nil, frame: nil, preview: nil
        )
        manifest.video = .init(timeline: "video/timeline.jsonl", endedAt: Date(), durationNanoseconds: 9_000_000_000, segments: [])
        manifest.video?.stillStretches = [
            ScreenVideoStretch(startNanoseconds: 1_000_000_000, durationNanoseconds: 3_500_000_000),
        ]
        let stored = try JSONDecoder().decode(DaemonCaptureManifest.self, from: JSONEncoder().encode(manifest))
        #expect(stored.video?.stillStretches == manifest.video?.stillStretches)

        let wire = try DaemonWireMapper.capture(DaemonCaptureStatus(resting: stored, directory: URL(fileURLWithPath: "/tmp")))
        let stretches = try #require(wire.video?.stillStretches)
        #expect(stretches.map(\.startMilliseconds) == [1_000])
        #expect(stretches.map(\.durationMilliseconds) == [3_500])

        manifest.video?.stillStretches = nil
        #expect(try DaemonWireMapper.capture(DaemonCaptureStatus(resting: manifest, directory: URL(fileURLWithPath: "/tmp"))).video?.stillStretches == nil)
    }
}
