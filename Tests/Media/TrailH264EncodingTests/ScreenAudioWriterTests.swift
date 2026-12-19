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

    // MARK: - Confirmed losses

    @Test("A silent stretch before failure and a quiet start after recovery are not lost sound")
    func silenceAroundFailure() {
        var losses = ScreenAudioLosses(sampleRate: 1_000)
        losses.accepted(50 ..< 100)
        losses.interrupt(at: 200_000_000)
        losses.interrupt(at: 300_000_000)
        losses.resume(at: 400_000_000)
        losses.accepted(500 ..< 600)
        losses.interrupt(at: 600_000_000)
        #expect(losses.finish(endingAt: 1_000_000_000) == [
            ScreenAudioGap(startNanoseconds: 200_000_000, durationNanoseconds: 200_000_000),
            ScreenAudioGap(startNanoseconds: 600_000_000, durationNanoseconds: 400_000_000)
        ])
    }

    @Test("Buffered samples bound a session interruption on both sides")
    func bufferedSamplesAtHandoff() {
        var losses = ScreenAudioLosses(sampleRate: 1_000)
        losses.accepted(0 ..< 100)
        losses.interrupt(at: 90_000_000)
        losses.accepted(100 ..< 110)
        losses.resume(at: 300_000_000)
        losses.accepted(290 ..< 400)
        #expect(losses.finish(endingAt: 500_000_000) == [
            ScreenAudioGap(startNanoseconds: 110_000_000, durationNanoseconds: 180_000_000)
        ])
    }

    @Test("Another interruption before PCM returns leaves one continuous loss")
    func emptyHandoff() {
        var losses = ScreenAudioLosses(sampleRate: 1_000)
        losses.expectPCM()
        losses.accepted(0 ..< 100)
        losses.interrupt(at: 100_000_000)
        losses.resume(at: 200_000_000)
        losses.dropped(210 ..< 220)
        losses.interrupt(at: 300_000_000)
        losses.resume(at: 400_000_000)
        losses.accepted(390 ..< 490)
        #expect(losses.finish(endingAt: 500_000_000) == [
            ScreenAudioGap(startNanoseconds: 100_000_000, durationNanoseconds: 290_000_000)
        ])
    }

    @Test("A tap whose only samples were discarded cannot report a silent recording")
    func discardedTap() {
        var losses = ScreenAudioLosses(sampleRate: 1_000)
        #expect(losses.permitsSilenceOnly)
        losses.accepted(100 ..< 200)
        losses.dropped(100 ..< 200)
        #expect(!losses.permitsSilenceOnly)
        #expect(losses.finish(endingAt: 150_000_000) == [
            ScreenAudioGap(startNanoseconds: 100_000_000, durationNanoseconds: 50_000_000)
        ])
    }

    @Test("A source that ends during teardown leaves no gap past the last picture")
    func interruptionAfterVideo() {
        var losses = ScreenAudioLosses(sampleRate: Self.rate)
        losses.accepted(0 ..< 4_800)
        losses.interrupt(at: 100_000_000)
        #expect(losses.finish(endingAt: 100_000_000) == nil)
    }

    @Test("The discarded backlog precedes refused packets on the video's clock")
    func lossesAtFlush() {
        var losses = ScreenAudioLosses(sampleRate: Self.rate, startNanoseconds: 70_000_000)
        losses.dropped(1_440 ..< 1_920)
        losses.dropped(1_920 ..< 2_400)
        losses.dropped(480 ..< 960)
        losses.dropped(960 ..< 1_440)
        #expect(losses.finish(endingAt: 115_000_000) == [
            ScreenAudioGap(startNanoseconds: 80_000_000, durationNanoseconds: 35_000_000)
        ])
    }

    @Test("The gap limit never turns a healthy interval into a loss")
    func lossLimit() {
        var losses = ScreenAudioLosses(sampleRate: 1_000)
        for index in 0 ..< ScreenAudioLosses.limit {
            losses.dropped(index * 2 ..< index * 2 + 1)
        }
        #expect(!losses.truncated)
        losses.dropped(3_000 ..< 3_001)
        #expect(losses.truncated)
        var clipped = losses
        _ = clipped.finish(endingAt: 3_000_000_000)
        #expect(!clipped.truncated)
        let expected = (0 ..< ScreenAudioLosses.limit).map {
            ScreenAudioGap(startNanoseconds: UInt64($0) * 2_000_000, durationNanoseconds: 1_000_000)
        }
        #expect(losses.finish(endingAt: 4_000_000_000) == expected)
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
        let clock = AudioClock(now: Self.zero + 10_000_000_000)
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
        #expect(track.gaps == nil)
        #expect(track.gapsTruncated == nil)
        #expect(track.byteCount > 0)
        // The track covers the whole video: lead-in, gap and tail are silence.
        let tolerance: UInt64 = 60_000_000
        #expect(track.durationNanoseconds + tolerance >= 4_000_000_000)

        let asset = AVURLAsset(url: directory.appendingPathComponent("audio.m4a"))
        let duration = try await asset.load(.duration).seconds
        #expect(abs(duration - 4.0) < 0.1)
    }

    // Regression: a simulator that stayed silent for a minute and then spoke lost the speech. The lead-in became
    // 10 s silence buffers that filled the writer's queue, and the block that followed was dropped.
    @Test("Sound that starts after a long silent stretch is in the file, at its time")
    func soundAfterLongSilenceIsKept() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let timeline = try ScreenVideoTimeline(
            url: directory.appendingPathComponent(ScreenVideoRequest.timelineFilename),
            startedAtMonotonicNanoseconds: Self.zero
        )
        let clock = AudioClock(now: Self.zero + 90_000_000_000)
        let writer = ScreenAudioWriter(directory: directory, timeline: timeline, clock: clock, hostNow: { clock.now() })

        // Nothing for 60 s, then 1 s of tone in 100 ms blocks, as a tap delivers it. The video lasts 62 s.
        for index in 0 ..< 10 {
            writer.appendPCM(tone(seconds: 0.1, hostNanoseconds: Self.zero + 60_000_000_000 + UInt64(index) * 100_000_000))
        }
        let sound = await writer.finish(endingAtOffset: 62_000_000_000)

        guard case let .recorded(track) = sound else {
            Issue.record("expected a recorded track, got \(sound)")
            return
        }
        #expect(track.durationNanoseconds + 60_000_000 >= 62_000_000_000)
        let url = directory.appendingPathComponent("audio.m4a")
        let lead = try await rms(of: url, from: 10, to: 59)
        let speech = try await rms(of: url, from: 60.2, to: 60.8)
        #expect(lead < 0.001)
        #expect(speech > 0.05)
    }

    @Test("A source that never delivers still yields silence for the video's length")
    func silentSourceIsSilence() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let timeline = try ScreenVideoTimeline(
            url: directory.appendingPathComponent(ScreenVideoRequest.timelineFilename),
            startedAtMonotonicNanoseconds: Self.zero
        )
        let writer = ScreenAudioWriter(directory: directory, timeline: timeline, clock: AudioClock(now: Self.zero))
        let sound = await writer.finish(endingAtOffset: 1_000_000_000)
        guard case let .recorded(track) = sound else {
            Issue.record("expected a recorded track, got \(sound)")
            return
        }
        #expect(track.durationNanoseconds >= 950_000_000)
    }

    @Test("The final stereo packet converts every frame without waiting for more input")
    func interruptedStereoPacket() throws {
        // Only the last 704 frames contain sound. Keep both channels distinct.
        var samples = [Int16](repeating: 0, count: 4_800 * 2)
        for frame in 4_096 ..< 4_800 {
            samples[frame * 2] = .min
            samples[frame * 2 + 1] = 16_384
        }
        let block = ScreenAudioPCMBlock(
            samples: samples.withUnsafeBytes { Data($0) },
            format: .int16,
            sampleRate: Self.rate,
            channels: 2,
            hostNanoseconds: Self.zero
        )
        let converted = try #require(block.directStereoSamples())
        #expect(converted.count == samples.count)
        #expect(converted.prefix(4_096 * 2).allSatisfy { $0 == 0 })
        #expect(converted.suffix(704 * 2).enumerated().allSatisfy {
            $0.element == ($0.offset.isMultiple(of: 2) ? -1 : 0.5)
        })
    }

    @Test("An empty replacement stream keeps the previous samples without extending them to the end of the video")
    func replacementWithoutPackets() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let timeline = try ScreenVideoTimeline(
            url: directory.appendingPathComponent(ScreenVideoRequest.timelineFilename),
            startedAtMonotonicNanoseconds: Self.zero
        )
        let clock = AudioClock(now: Self.zero)
        let writer = ScreenAudioWriter(directory: directory, timeline: timeline, clock: clock, hostNow: { clock.now() })
        writer.expectPCM()
        writer.appendPCM(ScreenAudioPCMBlock(
            samples: Data(repeating: 0, count: 4_800 * 2 * MemoryLayout<Float>.size),
            format: .float32,
            sampleRate: 48_000,
            channels: 2,
            hostNanoseconds: Self.zero
        ))
        clock.set(Self.zero + 200_000_000)
        writer.suspend()
        clock.set(Self.zero + 500_000_000)
        writer.resume()
        writer.expectPCM()

        let sound = await writer.finish(endingAtOffset: 1_000_000_000)
        guard case let .recorded(track) = sound else {
            Issue.record("expected the first source's samples, got \(sound)")
            return
        }
        #expect(track.durationNanoseconds == 100_000_000)
        #expect(track.gaps == [ScreenAudioGap(startNanoseconds: 200_000_000, durationNanoseconds: 800_000_000)])
    }

    @Test("A session can end before the first sample opens the track", arguments: [
        (false, false, UInt64(300_000_000)),  // A tap can be quiet after it attaches.
        (true, false, UInt64(500_000_000)),   // A packet stream must actually resume.
        (true, true, UInt64(600_000_000)),    // The stream failed before the session ended.
    ])
    func interruptedBeforeFirstSample(requiresSamples: Bool, failed: Bool, gapDuration: UInt64) async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let timeline = try ScreenVideoTimeline(
            url: directory.appendingPathComponent(ScreenVideoRequest.timelineFilename),
            startedAtMonotonicNanoseconds: Self.zero
        )
        let clock = AudioClock(now: Self.zero)
        let writer = ScreenAudioWriter(directory: directory, timeline: timeline, clock: clock, hostNow: { clock.now() })
        if requiresSamples { writer.expectPCM() }
        if failed {
            clock.set(Self.zero + 100_000_000)
            writer.markInterrupted()
        }
        clock.set(Self.zero + 200_000_000)
        writer.suspend()
        clock.set(Self.zero + 500_000_000)
        writer.resume()
        if requiresSamples { writer.expectPCM() }
        clock.set(Self.zero + 800_000_000)
        writer.appendPCM(ScreenAudioPCMBlock(
            samples: Data(repeating: 0, count: 4_800 * 2 * MemoryLayout<Int16>.size),
            format: .int16,
            sampleRate: Self.rate,
            channels: 2,
            hostNanoseconds: Self.zero + 700_000_000
        ))
        let sound = await writer.finish(endingAtOffset: 1_000_000_000)
        guard case let .recorded(track) = sound else {
            Issue.record("expected the replacement source's samples, got \(sound)")
            return
        }
        #expect(track.durationNanoseconds == 1_000_000_000)
        let start: UInt64 = failed ? 100_000_000 : 200_000_000
        #expect(track.gaps == [ScreenAudioGap(startNanoseconds: start, durationNanoseconds: gapDuration)])
    }

    @Test("An abandoned writer reports its reason and leaves no file")
    func abandonReportsReason() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let timeline = try ScreenVideoTimeline(
            url: directory.appendingPathComponent(ScreenVideoRequest.timelineFilename),
            startedAtMonotonicNanoseconds: Self.zero
        )
        let writer = ScreenAudioWriter(directory: directory, timeline: timeline, clock: AudioClock(now: Self.zero))
        writer.abandon(reason: .permissionDenied)
        writer.appendPCM(tone(seconds: 0.1, hostNanoseconds: Self.zero))
        let sound = await writer.finish(endingAtOffset: 1_000_000_000)
        #expect(sound == .unavailable(.permissionDenied))
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("audio.m4a").path))
    }

    @Test("A source let go with its Session does not end the sound: the next source goes on after silence")
    func soundGoesOnWithTheNextSource() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let timeline = try ScreenVideoTimeline(
            url: directory.appendingPathComponent(ScreenVideoRequest.timelineFilename),
            startedAtMonotonicNanoseconds: Self.zero
        )
        let clock = AudioClock(now: Self.zero + 1_500_000_000)
        let writer = ScreenAudioWriter(directory: directory, timeline: timeline, clock: clock, hostNow: { clock.now() })

        writer.appendPCM(tone(seconds: 1, hostNanoseconds: Self.zero))
        writer.suspend()
        writer.markInterrupted()
        writer.abandon(reason: .captureFailed)
        clock.set(Self.zero + 3_000_000_000)
        writer.resume()
        clock.set(Self.zero + 5_500_000_000)
        writer.appendPCM(tone(seconds: 1, hostNanoseconds: Self.zero + 4_000_000_000))
        writer.markInterrupted()
        let sound = await writer.finish(endingAtOffset: 6_000_000_000)

        guard case let .recorded(track) = sound else {
            Issue.record("expected a recorded track, got \(sound)")
            return
        }
        #expect(track.durationNanoseconds + 60_000_000 >= 5_000_000_000)
        #expect(track.durationNanoseconds <= 5_060_000_000)
        #expect(track.gaps == [
            ScreenAudioGap(startNanoseconds: 1_500_000_000, durationNanoseconds: 1_500_000_000),
            ScreenAudioGap(startNanoseconds: 5_500_000_000, durationNanoseconds: 500_000_000)
        ])
        let url = directory.appendingPathComponent("audio.m4a")
        #expect(try await rms(of: url, from: 0.2, to: 0.8) > 0.05)
        #expect(try await rms(of: url, from: 1.5, to: 3.5) < 0.001)
        #expect(try await rms(of: url, from: 4.2, to: 4.8) > 0.05)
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

    /// Root mean square of the decoded file's samples between `from` and `to` seconds (both channels).
    private func rms(of url: URL, from start: Double, to end: Double) async throws -> Double {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            Issue.record("the file has no audio track")
            return 0
        }
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 48_000),
            end: CMTime(seconds: end, preferredTimescale: 48_000)
        )
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        let provider = reader.outputProvider(for: output)
        try reader.start()
        var sum = 0.0
        var count = 0
        while let buffer = try await provider.next() {
            buffer.withUnsafeSampleBuffer { sample in
                guard let block = CMSampleBufferGetDataBuffer(sample) else { return }
                let length = CMBlockBufferGetDataLength(block)
                guard length > 0, length.isMultiple(of: MemoryLayout<Float>.size) else {
                    Issue.record("Expected complete Float32 samples")
                    return
                }
                var floats = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
                let status = floats.withUnsafeMutableBytes { raw in
                    CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
                }
                #expect(status == kCMBlockBufferNoErr)
                for sample in floats { sum += Double(sample) * Double(sample) }
                count += floats.count
            }
        }
        #expect(reader.status == .completed)
        guard count > 0 else { return 0 }
        return (sum / Double(count)).squareRoot()
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("screen-audio-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

private final class AudioClock: RuntimeClock {
    private let time: Mutex<UInt64>
    init(now: UInt64) { time = Mutex(now) }
    func set(_ now: UInt64) { time.withLock { $0 = now } }
    func now() -> UInt64 { time.withLock { $0 } }
    func sleep(untilMonotonicNanoseconds deadline: UInt64) async throws {}
}
