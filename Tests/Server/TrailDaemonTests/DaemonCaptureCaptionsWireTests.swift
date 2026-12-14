import Foundation
import Testing
import TrailAPITypes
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
}
