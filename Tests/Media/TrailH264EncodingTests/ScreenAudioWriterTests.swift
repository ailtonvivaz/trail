#if canImport(AVFoundation)
@preconcurrency import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import TrailScreenRecording
import TrailRuntime

@Suite("Screen audio writer (timing, silence filling, padding)", .timeLimit(.minutes(2)))
struct ScreenAudioWriterTests {
    private static let rate = 48_000
    private static let zero: UInt64 = 5_000_000_000

    // MARK: - Magic cookie

    @Test("The ASC is wrapped into an ES descriptor that ends with it")
    func esdsWrapsASC() {
        let asc = Data([0xF8, 0xE6, 0x50, 0x00])
        let esds = ScreenAudioMagicCookie.esds(audioSpecificConfig: asc)
        #expect(esds.first == 0x03)
        #expect(Int(esds[1]) == esds.count - 2)
        #expect(esds.range(of: Data([0x05, 0x04]) + asc) != nil)
        #expect(esds.suffix(3) == Data([0x06, 0x01, 0x02]))
    }

    // MARK: - Writer

    @Test("PCM with a gap and a short tail becomes one AAC file as long as the video")
    func writesPCMWithGapAndPadding() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let timeline = try ScreenVideoTimeline(
            url: directory.appendingPathComponent(ScreenVideoRequest.timelineFilename),
            startedAtMonotonicNanoseconds: Self.zero
        )
        let clock = FixedClock(now: Self.zero + 10_000_000_000)
        // Host uptime and the recording clock agree to the nanosecond here.
        let hostNow = clock
        let writer = ScreenAudioWriter(
            directory: directory,
            timeline: timeline,
            clock: clock,
            hostNow: { hostNow.now() }
        )

        // 0.0-0.5 s of a tone (mono Int16 at 44.1 kHz: converted, upmixed), then nothing until 2.0 s,
        // then 0.5 s more. The video lasts 4 s.
        writer.appendPCM(tone(seconds: 0.5, hostNanoseconds: Self.zero))
        writer.appendPCM(tone(seconds: 0.5, hostNanoseconds: Self.zero + 2_000_000_000))
        let sound = await writer.finish(endingAtOffset: 4_000_000_000)
        let again = await writer.finish(endingAtOffset: 9_000_000_000)
        #expect(sound == again)

        guard case let .recorded(track) = sound else {
            Issue.record("expected a recorded track, got \(sound)")
            return
        }
        #expect(track.file == "audio.m4a")
        #expect(track.codec == .aac)
        #expect(track.sampleRate == 48_000)
        #expect(track.channels == 2)
        #expect(track.startNanoseconds == 0)
        #expect(track.byteCount > 0)
        // The track covers the whole video: lead-in, gap and tail are silence.
        let tolerance: UInt64 = 60_000_000
        #expect(track.durationNanoseconds + tolerance >= 4_000_000_000)

        let asset = AVURLAsset(url: directory.appendingPathComponent("audio.m4a"))
        let duration = try await asset.load(.duration).seconds
        #expect(abs(duration - 4.0) < 0.1)
    }

    @Test("A source that never delivers still yields silence for the video's length")
    func silentSourceIsSilence() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let timeline = try ScreenVideoTimeline(
            url: directory.appendingPathComponent(ScreenVideoRequest.timelineFilename),
            startedAtMonotonicNanoseconds: Self.zero
        )
        let writer = ScreenAudioWriter(directory: directory, timeline: timeline, clock: FixedClock(now: Self.zero))
        let sound = await writer.finish(endingAtOffset: 1_000_000_000)
        guard case let .recorded(track) = sound else {
            Issue.record("expected a recorded track, got \(sound)")
            return
        }
        #expect(track.durationNanoseconds >= 950_000_000)
    }

    @Test("An abandoned writer reports its reason and leaves no file")
    func abandonReportsReason() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let timeline = try ScreenVideoTimeline(
            url: directory.appendingPathComponent(ScreenVideoRequest.timelineFilename),
            startedAtMonotonicNanoseconds: Self.zero
        )
        let writer = ScreenAudioWriter(directory: directory, timeline: timeline, clock: FixedClock(now: Self.zero))
        writer.abandon(reason: .permissionDenied)
        writer.appendPCM(tone(seconds: 0.1, hostNanoseconds: Self.zero))
        let sound = await writer.finish(endingAtOffset: 1_000_000_000)
        #expect(sound == .unavailable(.permissionDenied))
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("audio.m4a").path))
    }

    // MARK: - Helpers

    private func tone(seconds: Double, hostNanoseconds: UInt64) -> ScreenAudioPCMBlock {
        let rate = 44_100
        let frames = Int(Double(rate) * seconds)
        var samples = [Int16](repeating: 0, count: frames)
        for index in 0 ..< frames {
            samples[index] = Int16(8_000 * sin(2 * Double.pi * 440 * Double(index) / Double(rate)))
        }
        return ScreenAudioPCMBlock(
            samples: samples.withUnsafeBytes { Data($0) },
            format: .int16,
            sampleRate: rate,
            channels: 1,
            hostNanoseconds: hostNanoseconds
        )
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("screen-audio-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

/// A clock that stays where it is put.
private struct FixedClock: RuntimeClock {
    private let value: UInt64

    init(now: UInt64) {
        value = now
    }

    func now() -> UInt64 { value }

    func sleep(untilMonotonicNanoseconds deadline: UInt64) async throws {}
}
#endif
