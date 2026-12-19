import Foundation
import Testing
@testable import TrailRuntime

@Suite("ScreenVideoFrameRuns")
struct ScreenVideoFrameRunsTests {
    @Test("A first picture alone cannot establish equality", arguments: [false, true])
    func firstPicture(matches: Bool) {
        var evidence = ScreenVideoFrameRuns()
        evidence.observe(at: 0, matchingPrevious: matches)
        #expect(evidence.runs == [])
    }

    @Test("Consecutive matches count the first picture once and keep the real timestamps")
    func consecutive() {
        var evidence = ScreenVideoFrameRuns()
        evidence.observe(at: 0, matchingPrevious: false)
        evidence.observe(at: 1_000_000_000, matchingPrevious: true)
        evidence.observe(at: 1_100_000_000, matchingPrevious: true)
        evidence.observe(at: 2_099_999_999, matchingPrevious: true)
        #expect(evidence.runs == [
            .init(startNanoseconds: 0, endNanoseconds: 2_099_999_999, frames: 4),
        ])
    }

    @Test("A change starts a new baseline and an interruption breaks the next comparison")
    func changeAndInterruption() {
        var evidence = ScreenVideoFrameRuns()
        evidence.observe(at: 10, matchingPrevious: false)
        evidence.observe(at: 20, matchingPrevious: true)
        evidence.observe(at: 30, matchingPrevious: false)
        evidence.observe(at: 40, matchingPrevious: true)
        evidence.interrupt()
        evidence.observe(at: 50, matchingPrevious: true)
        evidence.observe(at: 60, matchingPrevious: true)
        #expect(evidence.runs == [
            .init(startNanoseconds: 10, endNanoseconds: 20, frames: 2),
            .init(startNanoseconds: 30, endNanoseconds: 40, frames: 2),
            .init(startNanoseconds: 50, endNanoseconds: 60, frames: 2),
        ])
    }

    @Test("Duplicate and regressing timestamps cannot connect two runs", arguments: [UInt64(20), 19, 0])
    func invalidTimestamp(time: UInt64) {
        var evidence = ScreenVideoFrameRuns()
        evidence.observe(at: 10, matchingPrevious: false)
        evidence.observe(at: 20, matchingPrevious: true)
        evidence.observe(at: time, matchingPrevious: true)
        evidence.observe(at: 30, matchingPrevious: true)
        evidence.observe(at: 40, matchingPrevious: true)
        #expect(evidence.runs == [
            .init(startNanoseconds: 10, endNanoseconds: 20, frames: 2),
            .init(startNanoseconds: 30, endNanoseconds: 40, frames: 2),
        ])
    }

    @Test("Even identical pictures cannot bridge a gap longer than one second")
    func gap() {
        var evidence = ScreenVideoFrameRuns()
        evidence.observe(at: 0, matchingPrevious: false)
        evidence.observe(at: 100, matchingPrevious: true)
        evidence.observe(at: 1_000_000_101, matchingPrevious: true)
        evidence.observe(at: 1_000_000_102, matchingPrevious: true)
        evidence.observe(at: .max, matchingPrevious: true)
        #expect(evidence.runs == [
            .init(startNanoseconds: 0, endNanoseconds: 100, frames: 2),
            .init(startNanoseconds: 1_000_000_101, endNanoseconds: 1_000_000_102, frames: 2),
        ])
    }

    @Test("A full budget can extend its last run but cannot add or replace a run")
    func limit() {
        var evidence = ScreenVideoFrameRuns()
        for tick in 0..<8_192 {
            evidence.observe(at: UInt64(tick), matchingPrevious: !tick.isMultiple(of: 2))
        }
        evidence.observe(at: 8_192, matchingPrevious: true)
        evidence.observe(at: 8_193, matchingPrevious: false)
        evidence.observe(at: 8_194, matchingPrevious: true)
        #expect(evidence.runs.count == 4_096)
        #expect(evidence.runs.first == ScreenVideoFrameRun(startNanoseconds: 0, endNanoseconds: 1, frames: 2))
        #expect(evidence.runs.last == ScreenVideoFrameRun(startNanoseconds: 8_190, endNanoseconds: 8_192, frames: 3))
    }

    @Suite("ScreenVideoSegment")
    struct Segment {
        private func payload(_ field: String) -> Data {
            Data("""
            {"byteCount":20,"codec":"h264","file":"panel.mp4","frames":2,\(field)\
            "panel":"panel-0","pixelSize":{"height":320,"width":160},"skippedFrames":0,"startNanoseconds":10}
            """.utf8)
        }

        @Test("Legacy, measured with no matches, and measured with matches stay distinct", arguments: [
            (nil as [ScreenVideoFrameRun]?, ""),
            ([], #""identicalFrames":[],"#),
            ([ScreenVideoFrameRun(startNanoseconds: 10, endNanoseconds: 30, frames: 2)],
             #""identicalFrames":[{"endNanoseconds":30,"frames":2,"startNanoseconds":10}],"#),
        ])
        func roundTrip(runs: [ScreenVideoFrameRun]?, field: String) throws {
            let segment = ScreenVideoSegment(
                panel: "panel-0", file: "panel.mp4", pixelSize: try ScreenPixelSize(width: 160, height: 320),
                codec: "h264", startNanoseconds: 10, frames: 2, skippedFrames: 0, byteCount: 20, identicalFrames: runs
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let bytes = try encoder.encode(segment)
            #expect(bytes == payload(field))
            #expect(try JSONDecoder().decode(ScreenVideoSegment.self, from: bytes) == segment)
        }

        @Test("A malformed run cannot silently become a legacy segment")
        func malformed() {
            let bytes = payload(#""identicalFrames":[{"startNanoseconds":10,"endNanoseconds":30}],"#)
            #expect(throws: DecodingError.self) {
                try JSONDecoder().decode(ScreenVideoSegment.self, from: bytes)
            }
        }
    }
}
