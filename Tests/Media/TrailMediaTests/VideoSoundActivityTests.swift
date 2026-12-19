import AVFoundation
import Foundation
import Testing
import TrailVideoTiming
@testable import TrailMedia

@Suite("Sound activity")
struct VideoSoundActivityTests {
    private let window: UInt64 = 20_000_000
    private let padding: UInt64 = 100_000_000

    @Test("Silence leaves nothing audible; time the windows do not cover stays audible")
    func silenceAndCoverage() {
        let silent = [Float](repeating: 0.000_1, count: 50)
        #expect(VideoSoundActivity.ranges(peaks: silent, start: 0, duration: 1_000_000_000).isEmpty)
        #expect(VideoSoundActivity.ranges(peaks: silent, start: 200_000_000, duration: 1_500_000_000) == [
            0 ..< 200_000_000, 1_200_000_000 ..< 1_500_000_000,
        ])
        #expect(VideoSoundActivity.ranges(peaks: [], start: 0, duration: 0).isEmpty)
    }

    @Test("A sound keeps its padding on both sides, and close sounds merge")
    func paddingAndMerge() {
        var peaks = [Float](repeating: 0, count: 100)
        peaks[10] = 0.5
        #expect(VideoSoundActivity.ranges(peaks: peaks, start: 0, duration: 2_000_000_000) == [
            100_000_000 ..< 320_000_000,
        ])
        peaks[18] = 0.5
        #expect(VideoSoundActivity.ranges(peaks: peaks, start: 0, duration: 2_000_000_000) == [
            100_000_000 ..< 480_000_000,
        ])
        peaks[0] = 0.5
        peaks[99] = 0.5
        let ranges = VideoSoundActivity.ranges(peaks: peaks, start: 0, duration: 2_000_000_000)
        #expect(ranges.first?.lowerBound == 0)
        #expect(ranges.last?.upperBound == 2_000_000_000)
    }

    @Test("A level at the threshold or not a number counts as sound")
    func thresholdAndNaN() {
        let level = VideoSoundActivity.audibleLevel
        #expect(VideoSoundActivity.ranges(peaks: [0, level, 0], start: 0, duration: 60_000_000) == [0 ..< 60_000_000])
        #expect(VideoSoundActivity.ranges(peaks: [0, .nan, 0], start: 0, duration: 60_000_000) == [0 ..< 60_000_000])
        #expect(VideoSoundActivity.ranges(peaks: [0, level.nextDown, 0], start: 0, duration: 60_000_000).isEmpty)
    }

    @Test("A file with tone, silence and tone is audible only around the tones", .timeLimit(.minutes(1)))
    func fileRoundTrip() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try Self.writeSound(in: folder, seconds: [true, false, false, true])
        // A reader holds its thread: like the daemon, read on an export thread.
        let ranges = try await VideoExportQueue.run {
            try await VideoSoundActivity.audibleRanges(file: url, startNanoseconds: 0, duration: 4_000_000_000)
        }
        #expect(ranges.count == 2)
        let first = try #require(ranges.first)
        let last = try #require(ranges.last)
        #expect(first.lowerBound == 0)
        #expect(first.upperBound >= 1_000_000_000 && first.upperBound <= 1_200_000_000)
        #expect(last.lowerBound >= 2_800_000_000 && last.lowerBound <= 3_000_000_000)
        #expect(last.upperBound == 4_000_000_000)
    }

    @Test("The export's sound takes the same cut as the picture", .timeLimit(.minutes(1)))
    func soundFollowsEdits() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try Self.writeSound(in: folder, seconds: [true, false, false, true])
        let map = VideoTimeMap(duration: 4_000_000_000, sections: [1_500_000_000 ..< 2_500_000_000], accelerated: false)
        let movie = folder.appendingPathComponent("out.m4a")
        try await VideoExportQueue.run {
            let writer = try AVAssetWriter(outputURL: movie, fileType: .m4a)
            let audio = try #require(await VideoAudioTrackWriter.attach(
                file: url, startNanoseconds: 0, endNanoseconds: 4_000_000_000, edits: map.edits, to: writer
            ))
            #expect(writer.startWriting())
            writer.startSession(atSourceTime: .zero)
            try await audio.drain()
            writer.endSession(atSourceTime: CMTime(value: 3, timescale: 1))
            await writer.finishWriting()
            #expect(writer.status == .completed)
        }
        let track = try #require(try await AVURLAsset(url: movie).loadTracks(withMediaType: .audio).first)
        let duration = try await track.load(.timeRange).duration.seconds
        #expect(abs(duration - 3) < 0.05)
    }

    /// One second of tone or silence per entry, mono 48 kHz.
    static func writeSound(in folder: URL, seconds: [Bool]) throws -> URL {
        let url = folder.appendingPathComponent("sound.caf")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        buffer.frameLength = buffer.frameCapacity
        let samples = try #require(buffer.floatChannelData)[0]
        for audible in seconds {
            for index in 0..<48_000 {
                samples[index] = audible ? 0.5 * sin(2 * Float.pi * Float(index % 48) / 48) : 0
            }
            try file.write(from: buffer)
        }
        return url
    }
}
