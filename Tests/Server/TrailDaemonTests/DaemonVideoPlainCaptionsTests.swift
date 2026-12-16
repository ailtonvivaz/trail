#if canImport(AVFoundation)
import AVFoundation
import CoreVideo
import Foundation
import Testing
import TrailMedia
import TrailRuntime
@testable import TrailDaemon

/// An unframed export draws the screen reader's captions on the picture, even on a screen that
/// stood still: the screen sends a picture only when it changes, so the export writes the last one
/// again where a caption comes or goes.
@Suite("Daemon unframed video captions")
struct DaemonVideoPlainCaptionsTests {
    /// The second case has times between milliseconds, as the recording's nanoseconds give.
    @Test(
        "a caption said on a still screen appears and goes at its own times",
        .timeLimit(.minutes(1)),
        arguments: [(1.0, 2.0), (1.2344, 2.3454)]
    )
    func captionOnStillScreen(start: Double, end: Double) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("plain-captions-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // A white screen that changed only at the start and at 3 s, in a 4 s video.
        try await Self.writeSegment(to: folder.appendingPathComponent("segment.mp4"), times: [0, 3])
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
                frames: 2,
                skippedFrames: 0,
                byteCount: 1
            )]
        )
        let file = folder.appendingPathComponent("export.mp4")
        _ = try await DaemonVideoPlainExporter.export(
            captureID: "01J0000000000000000000000A",
            video: video,
            directory: folder,
            codec: .h264,
            captions: [VideoCaption(text: "OK, Botão", start: start, end: end)],
            to: file
        )

        let pictures = try await Self.pictures(file)
        let times = pictures.map(\.time)
        for change in [start, end] {
            #expect(times.contains { $0 >= change && $0 < change + 0.003 }, "\(change) in \(times)")
        }
        // Halfway up the strip, in its side padding: dark while said, white before and after.
        let strips = try #require(VideoCaptionStrips(
            captions: [VideoCaption(text: "OK, Botão", start: start, end: end)],
            canvas: CGSize(width: 160, height: 320)
        ))
        let strip = try #require(strips.strip(at: start))
        let probe = (x: Int(strip.frame.minX) + 3, y: 320 - Int(strip.frame.midY))
        for picture in pictures {
            let green = Self.green(picture.buffer, x: probe.x, y: probe.y)
            if picture.time >= start, picture.time < end {
                #expect(green < 110, "at \(picture.time)")
            } else {
                #expect(green > 200, "at \(picture.time)")
            }
        }
    }

    @Test("a video with recorded sound and captions finishes its export", .timeLimit(.minutes(1)))
    func soundAndCaptionsFinish() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("plain-sound-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await Self.writeSegment(to: folder.appendingPathComponent("segment.mp4"), times: [0, 11], seconds: 12)
        try Data().write(to: folder.appendingPathComponent("timeline.jsonl"))
        let byteCount = try Self.writeNoise(to: folder.appendingPathComponent("audio.m4a"), seconds: 12)
        var video = DaemonCaptureManifest.Video(
            timeline: "timeline.jsonl",
            endedAt: Date(),
            durationNanoseconds: 12_000_000_000,
            segments: [ScreenVideoSegment(
                panel: "panel-0",
                file: "segment.mp4",
                pixelSize: try ScreenPixelSize(width: 160, height: 320),
                codec: "h264",
                startNanoseconds: 0,
                frames: 2,
                skippedFrames: 0,
                byteCount: 1
            )]
        )
        video.sound = .recorded(ScreenAudioTrack(
            file: "audio.m4a",
            startNanoseconds: 0,
            codec: .aac,
            sampleRate: 48_000,
            channels: 2,
            byteCount: byteCount,
            durationNanoseconds: 12_000_000_000
        ))
        let file = folder.appendingPathComponent("export.mp4")
        _ = try await DaemonVideoPlainExporter.export(
            captureID: "01J0000000000000000000000B",
            video: video,
            directory: folder,
            codec: .h264,
            // Many captions: the subtitle track cannot be written all at once, so it must keep moving
            // while the sound drains.
            captions: (0..<12).map { VideoCaption(text: "Item \($0)", start: Double($0), end: Double($0) + 0.5) },
            to: file
        )
        let tracks = try await AVURLAsset(url: file).load(.tracks)
        #expect(Set(tracks.map(\.mediaType)) == [.audio, .subtitle, .video])
    }

    /// Writes `seconds` of AAC noise, as the device's sound is recorded, and returns its size. Noise
    /// and not silence: silence compresses to almost nothing, so the writer never has to wait for it.
    private static func writeNoise(to url: URL, seconds: Int) throws -> UInt64 {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        do {
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
            ])
            let noise = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(48_000 * seconds)))
            noise.frameLength = noise.frameCapacity
            let channels = try #require(noise.floatChannelData)
            // A fixed sequence, so every run writes the same sound.
            var state: UInt32 = 1
            for frame in 0..<Int(noise.frameLength) {
                for channel in 0..<2 {
                    state = state &* 1_664_525 &+ 1_013_904_223
                    channels[channel][frame] = Float(state) / Float(UInt32.max) - 0.5
                }
            }
            try file.write(from: noise)
        }
        return try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64 ?? 0
    }

    private static func writeSegment(to url: URL, times: [Double], seconds: Double = 4) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 320,
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 160, 320, kCVPixelFormatType_32BGRA, nil, &buffer)
        let picture = try #require(buffer)
        CVPixelBufferLockBaseAddress(picture, [])
        memset(CVPixelBufferGetBaseAddress(picture), 0xFF, CVPixelBufferGetBytesPerRow(picture) * 320)
        CVPixelBufferUnlockBaseAddress(picture, [])
        for time in times {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            #expect(adaptor.append(picture, withPresentationTime: CMTime(seconds: time, preferredTimescale: 600)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: seconds, preferredTimescale: 600))
        await writer.finishWriting()
        #expect(writer.status == .completed, "\(String(describing: writer.error))")
    }

    private static func pictures(_ url: URL) async throws -> [(time: Double, buffer: CVPixelBuffer)] {
        let reader = try AVAssetReader(asset: AVURLAsset(url: url))
        let track = try #require(try await reader.asset.loadTracks(withMediaType: .video).first)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
        ])
        reader.add(output)
        #expect(reader.startReading())
        var pictures: [(time: Double, buffer: CVPixelBuffer)] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            pictures.append((CMSampleBufferGetPresentationTimeStamp(sample).seconds, buffer))
        }
        return pictures
    }

    /// The green byte at `x`, `y` (rows from the top) of a 32BGRA picture.
    private static func green(_ buffer: CVPixelBuffer, x: Int, y: Int) -> UInt8 {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        return base[y * CVPixelBufferGetBytesPerRow(buffer) + x * 4 + 1]
    }
}
#endif
