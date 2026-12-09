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

    // MARK: - Clock map

    @Test("Host stamp converts to the recording clock through the offset read with it")
    func clockMapUsesOffsetOfBothClocks() {
        let map = ScreenAudioClockMap(zeroNanoseconds: Self.zero)
        // The recording clock is 3 s ahead of host uptime (the Mac slept); the stamp is 100 ms in the past.
        let nowHost: UInt64 = 10_000_000_000
        let nowRecording: UInt64 = 13_000_000_000
        let stamp = nowHost - 100_000_000
        let offset = map.offset(hostNanoseconds: stamp, nowHostNanoseconds: nowHost, nowRecordingNanoseconds: nowRecording)
        // stamp on the recording clock = 12.9 s; zero = 5 s.
        #expect(offset == 7_900_000_000)
    }

    @Test("A stamp before the recording's zero is offset zero")
    func clockMapClampsBeforeZero() {
        let map = ScreenAudioClockMap(zeroNanoseconds: Self.zero)
        let offset = map.offset(hostNanoseconds: 1_000, nowHostNanoseconds: 2_000, nowRecordingNanoseconds: 3_000)
        #expect(offset == 0)
    }

    @Test("A later sleep changes the offset of later blocks, not of earlier ones")
    func clockMapFollowsSleep() {
        let map = ScreenAudioClockMap(zeroNanoseconds: 0)
        let before = map.offset(hostNanoseconds: 1_000_000_000, nowHostNanoseconds: 1_000_000_000, nowRecordingNanoseconds: 1_000_000_000)
        let after = map.offset(hostNanoseconds: 2_000_000_000, nowHostNanoseconds: 2_000_000_000, nowRecordingNanoseconds: 62_000_000_000)
        #expect(before == 1_000_000_000)
        #expect(after == 62_000_000_000)
    }

    // MARK: - Gap planner

    @Test("A contiguous block adds no silence; jitter below the tolerance is not a gap")
    func plannerIgnoresJitter() {
        var planner = ScreenAudioGapPlanner(sampleRate: Self.rate)
        planner.didWrite(frames: 4_800)  // 100 ms
        #expect(planner.silenceFrames(beforeBlockAt: 100_000_000) == 0)
        #expect(planner.silenceFrames(beforeBlockAt: 101_500_000) == 0)
        // 5 ms late is a gap: 240 frames of silence keep the rest of the track in place.
        #expect(planner.silenceFrames(beforeBlockAt: 105_000_000) == 240)
        #expect(planner.silenceFrames(beforeBlockAt: 90_000_000) == 0)
    }

    @Test("A block past the tolerance opens a gap of the missing frames")
    func plannerFillsGap() {
        var planner = ScreenAudioGapPlanner(sampleRate: Self.rate)
        planner.didWrite(frames: 4_800)  // expects next at 100 ms
        // Next block at 600 ms: 500 ms of silence = 24 000 frames.
        #expect(planner.silenceFrames(beforeBlockAt: 600_000_000) == 24_000)
    }

    @Test("The first block late in the recording gets silence from zero")
    func plannerFillsLeadIn() {
        let planner = ScreenAudioGapPlanner(sampleRate: Self.rate)
        #expect(planner.silenceFrames(beforeBlockAt: 2_000_000_000) == 96_000)
    }

    @Test("Finish pads the track up to the video's end, and never trims")
    func plannerPadsToEnd() {
        var planner = ScreenAudioGapPlanner(sampleRate: Self.rate)
        planner.didWrite(frames: 48_000)
        #expect(planner.paddingFrames(upTo: 3_000_000_000) == 96_000)
        #expect(planner.paddingFrames(upTo: 1_000_000_000) == 0)
        #expect(planner.paddingFrames(upTo: 500_000_000) == 0)
    }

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
