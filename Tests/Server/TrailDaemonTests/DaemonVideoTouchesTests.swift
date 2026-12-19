#if canImport(AVFoundation)
import CoreGraphics
import CoreVideo
import Foundation
import Testing
import TrailRuntime
@testable import TrailDaemon

@Suite("Unframed touch trails")
struct DaemonVideoTouchesTests {
    @Test("The touch stays visible until the end of its fade")
    func tap() throws {
        let touches = try Self.fixture(milliseconds: 0)
        #expect(touches.windows == [100_000_000..<600_000_000])
        let times: [UInt64] = [99_999_999, 100_000_000, 599_999_999, 600_000_000]
        #expect(times.map { touches.isActive(at: $0) } == [false, true, true, false])
    }

    @Test("An impossible duration in an imported timeline cannot schedule or replay a touch")
    func oversizedDuration() throws {
        let touches = try Self.fixture(milliseconds: UInt64.max)
        #expect(touches.windows == [])
        #expect(!touches.isActive(at: 100_000_000))
    }

    @Test(
        "The finger follows the displayed picture through rotation and letterboxing",
        arguments: [(0, 120, 40), (1, 280, 120), (2, 200, 280), (3, 40, 200)]
    )
    func rotation(turns: Int, x: Int, y: Int) throws {
        let touches = try Self.fixture(milliseconds: 100, turns: turns)
        // A 160 × 320 panel in a square. A held frame still has the old orientation.
        let held = try Self.picture()
        let rotated = try Self.picture()
        touches.draw(on: held, at: 150_000_000, pictureNanoseconds: 100_000_000)
        touches.draw(on: rotated, at: 150_000_000)
        #expect(Self.hasRed(held, x: 120, y: 40))
        #expect(Self.hasRed(rotated, x: x, y: y))
    }

    private static func fixture(milliseconds: UInt64, turns: Int = 0) throws -> DaemonVideoTouches {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let action = ScreenVideoAction(
            name: "touch", driver: .agent, points: [.init(x: 0.25, y: 0.125, ms: 0)],
            durationMilliseconds: milliseconds
        )
        try JSONEncoder().encode(ScreenVideoEvent(t: 100_000_000, kind: .action, action: action)).write(to: url)
        let segment = ScreenVideoSegment(
            panel: "panel-0", file: "segment.mp4", pixelSize: try ScreenPixelSize(width: 160, height: 320),
            codec: "h264", startNanoseconds: 0, frames: 1, skippedFrames: 0, byteCount: 1
        )
        let video = DaemonCaptureManifest.Video(
            timeline: url.lastPathComponent, endedAt: nil, durationNanoseconds: 1_000_000_000, segments: [segment]
        )
        return DaemonVideoTouches(
            timelineURL: url, color: CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1), video: video,
            rotation: .init(turns: [.init(t: 125_000_000, quarterTurns: turns)], foldable: false)
        )
    }

    private static func picture() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 320, 320, kCVPixelFormatType_32BGRA, nil, &buffer)
        let picture = try #require(buffer)
        CVPixelBufferLockBaseAddress(picture, [])
        defer { CVPixelBufferUnlockBaseAddress(picture, []) }
        let data = try #require(CVPixelBufferGetBaseAddress(picture))
        memset(data, 0, CVPixelBufferGetBytesPerRow(picture) * 320)
        return picture
    }

    private static func hasRed(_ picture: CVPixelBuffer, x: Int, y: Int) -> Bool {
        CVPixelBufferLockBaseAddress(picture, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
        let offset = CVPixelBufferGetBytesPerRow(picture) * y + x * 4 + 2
        return (CVPixelBufferGetBaseAddress(picture)?.load(fromByteOffset: offset, as: UInt8.self) ?? 0) > 0
    }
}
#endif
