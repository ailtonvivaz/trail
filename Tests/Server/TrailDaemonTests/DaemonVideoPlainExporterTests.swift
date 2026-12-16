#if canImport(AVFoundation)
import Foundation
import Testing
import TrailRuntime
@testable import TrailDaemon

@Suite("Daemon unframed video export")
struct DaemonVideoPlainExporterTests {
    /// Each export waits for its pictures on a thread; on Swift's shared ones, one per core takes them
    /// all and this test never ends, its time limit included.
    @Test("more exports at once than the Mac has cores all finish", .timeLimit(.minutes(1)))
    func manyAtOnce() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("plain-many-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await PlainExportFixture.writeSegment(to: folder.appendingPathComponent("segment.mp4"), times: [0, 1, 2, 3])
        try Data().write(to: folder.appendingPathComponent("timeline.jsonl"))
        let video = DaemonCaptureManifest.Video(
            timeline: "timeline.jsonl",
            endedAt: Date(),
            durationNanoseconds: 4_000_000_000,
            segments: [ScreenVideoSegment(
                panel: "panel-0",
                file: "segment.mp4",
                pixelSize: try ScreenPixelSize(width: 160, height: 320),
                codec: "h264",
                startNanoseconds: 0,
                frames: 4,
                skippedFrames: 0,
                byteCount: 1
            )]
        )
        let count = ProcessInfo.processInfo.activeProcessorCount * 2
        let frames = try await withThrowingTaskGroup(of: UInt64.self) { group in
            for index in 0..<count {
                group.addTask {
                    try await DaemonVideoPlainExporter.export(
                        captureID: "01J0000000000000000000000C",
                        video: video,
                        directory: folder,
                        codec: .h264,
                        to: folder.appendingPathComponent("export-\(index).mp4")
                    ).frames
                }
            }
            return try await group.reduce(into: [UInt64]()) { $0.append($1) }
        }
        #expect(frames == Array(repeating: 4, count: count))
    }
}
#endif
