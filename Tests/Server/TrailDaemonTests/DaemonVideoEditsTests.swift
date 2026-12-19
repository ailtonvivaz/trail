#if canImport(AVFoundation)
import AVFoundation
import CoreVideo
import Foundation
import Testing
import TrailMedia
import TrailRuntime
@testable import TrailDaemon

@Suite("Capture export timing")
struct DaemonVideoEditsTests {
    @Test("Only the compact option selects the smaller profile", arguments: [
        VideoEditPlan.Mode.original, .smart, .accelerated, .highlights,
    ])
    func compressionIsIndependentOfTime(mode: VideoEditPlan.Mode) {
        let duration: UInt64 = 14_000_000_000
        let plan = VideoEditPlan(
            duration: duration, mode: mode, confirmedPauses: [4_760_000_000 ..< 11_000_000_000],
            restored: [], failures: [], minimumPause: VideoEditPlan.defaultMinimumPause,
            context: VideoEditPlan.defaultContext, beforeFailure: VideoEditPlan.defaultBeforeFailure,
            protected: [], events: [], hasAudio: false
        )
        let full = DaemonCaptureExportOptions(mode: mode).timing(plan)
        let compact = DaemonCaptureExportOptions(mode: mode, compact: true).timing(plan)
        #expect(full.bitRate == .original)
        #expect(compact.bitRate == .compact)
        #expect(full.outputDuration == plan.outputDuration)
        #expect(compact.outputDuration == plan.outputDuration)
        #expect(full.markers == compact.markers)
        #expect(full.markers.isEmpty == (mode == .original))
        #expect(full.map?.sourceTime(7_000_000_000) == compact.map?.sourceTime(7_000_000_000))
    }

    @Test("The marker of the second pause is on the edited clock and omits the number of seconds")
    func multipleIndicators() {
        func markers(_ mode: VideoEditPlan.Mode) -> [VideoCaption] {
            let plan = VideoEditPlan(
                duration: 10_000_000_000, mode: mode,
                confirmedPauses: [0..<3_000_000_000, 5_000_000_000..<8_000_000_000],
                restored: [], failures: [], minimumPause: 2_000_000_000, context: 500_000_000,
                beforeFailure: 10_000_000_000, protected: [], events: [], hasAudio: false
            )
            return DaemonCaptureExportOptions(mode: mode, context: 500_000_000).timing(plan).markers
        }
        #expect(markers(.smart) == [
            VideoCaption(text: "»", start: 0, end: 0.5), VideoCaption(text: "»", start: 3, end: 3.5),
        ])
        #expect(markers(.accelerated) == [
            VideoCaption(text: "4×", start: 0.5, end: 1), VideoCaption(text: "4×", start: 4, end: 4.5),
        ])
    }

    @Test("Compact export holds the first real picture back to zero and preserves the exact stop time", .timeLimit(.minutes(1)))
    func lateFirstPicture() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("segment.mp4")
        let times = [0.24, 0.75, 1.8]
        try await PlainExportFixture.writeSegment(to: file, times: times, seconds: 2)
        let bytes = try #require(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let size = try ScreenPixelSize(width: 160, height: 320)
        let event = ScreenVideoEvent(t: 240_000_000, kind: .segment, panel: "panel-0", file: "segment.mp4", pixelSize: size)
        let line = try JSONEncoder().encode(event) + Data([10])
        try line.write(to: folder.appendingPathComponent("timeline.jsonl"))
        let video = DaemonCaptureManifest.Video(
            timeline: "timeline.jsonl", endedAt: Date(), durationNanoseconds: 2_000_750_000,
            segments: [.init(
                panel: "panel-0", file: "segment.mp4", pixelSize: size, codec: "h264", startNanoseconds: event.t,
                frames: UInt64(times.count), skippedFrames: 0, byteCount: UInt64(bytes)
            )]
        )
        let options = DaemonCaptureExportOptions(framed: false, codec: .h264, compact: true)
        let output = folder.appendingPathComponent("compact.mp4")
        let export = try await DaemonVideoPlainExporter.export(
            captureID: "example", video: video, directory: folder, codec: options.codec,
            timing: options.timing(nil, recordedDuration: video.durationNanoseconds), to: output
        )
        #expect(export.durationNanoseconds == 2_000_750_000)
        try await VideoExportQueue.run {
            let movie = AVURLAsset(url: output)
            let duration = try await movie.load(.duration)
            #expect(duration == CMTime(value: 120_045, timescale: 60_000))
            let track = try #require(try await movie.loadTracks(withMediaType: .video).first)
            let reader = try AVAssetReader(asset: movie)
            let pictures = AVAssetReaderTrackOutput(track: track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            ])
            reader.add(pictures)
            try #require(reader.startReading())
            defer { reader.cancelReading() }
            // The white panel must replace any black lead-in. Later changes stay on their original clock.
            let first = try #require(pictures.copyNextSampleBuffer())
            #expect(CMSampleBufferGetPresentationTimeStamp(first) == .zero)
            let buffer = try #require(CMSampleBufferGetImageBuffer(first))
            try Self.expectWhiteCenter(buffer)
            for tick: Int64 in [45_000, 108_000] {
                let next = try #require(pictures.copyNextSampleBuffer())
                #expect(CMSampleBufferGetPresentationTimeStamp(next) == CMTime(value: tick, timescale: 60_000))
            }
        }
    }

    private static func expectWhiteCenter(_ buffer: CVPixelBuffer) throws {
        try #require(CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let center = CVPixelBufferGetHeight(buffer) / 2 * CVPixelBufferGetBytesPerRow(buffer) + CVPixelBufferGetWidth(buffer) / 2 * 4
        #expect(min(base[center], base[center + 1], base[center + 2]) > 200)
    }

    private static func makeRecording(
        in folder: URL
    ) async throws -> (video: DaemonCaptureManifest.Video, segment: Data, original: Data) {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("segment.mp4")
        let times: [Double] = [0, 0.25, 1, 1.75, 2, 2.5, 3, 4, 5, 6, 7, 8, 9]
        try await PlainExportFixture.writeSegment(to: file, times: times, seconds: 10)
        let original = try Data(contentsOf: file)
        let size = try ScreenPixelSize(width: 160, height: 320)
        let event = ScreenVideoEvent(t: 0, kind: .segment, panel: "panel-0", file: "segment.mp4", pixelSize: size)
        let timeline = folder.appendingPathComponent("timeline.jsonl")
        let line = try JSONEncoder().encode(event) + Data([10])
        try line.write(to: timeline)
        let video = DaemonCaptureManifest.Video(
            timeline: "timeline.jsonl", endedAt: Date(), durationNanoseconds: 10_000_000_000,
            segments: [.init(
                panel: "panel-0", file: "segment.mp4", pixelSize: size, codec: "h264", startNanoseconds: 0,
                frames: UInt64(times.count), skippedFrames: 0, byteCount: UInt64(original.count)
            )]
        )
        return (video, line, original)
    }

    @Test("An observed pause needs both gestures and preserves speech even with captions hidden", .timeLimit(.minutes(1)))
    func observedPause() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (recording, segment, _) = try await Self.makeRecording(in: folder)
        let automatic = DaemonCaptureExportOptions(
            captions: false, mode: .smart, minimumPause: 2_000_000_000, context: 500_000_000
        )
        func edits(
            _ video: DaemonCaptureManifest.Video, events: [ScreenVideoEvent], options: DaemonCaptureExportOptions
        ) async throws -> [Range<UInt64>] {
            var timeline = segment
            for event in events {
                timeline.append(try JSONEncoder().encode(event))
                timeline.append(10)
            }
            try timeline.write(to: folder.appendingPathComponent(video.timeline))
            let result = try await DaemonVideoEdits.plan(video, directory: folder, options: options)
            return try #require(result).edits.map(\.source)
        }

        let first = ScreenVideoEvent(t: 500_000_000, kind: .action, action: .init(name: "tap", driver: .human))
        let last = ScreenVideoEvent(t: 8_500_000_000, kind: .action, action: .init(name: "tap", driver: .agent))
        let gestures = [first, last]
        var video = recording
        // Precise readiness samples, independent of both the gesture times and the playback preview.
        video.idleSections = [2_000_000_000..<4_000_000_000]
        #expect(try await edits(video, events: gestures, options: automatic).isEmpty)
        video.observedPauses = [1_000_000_123..<7_999_999_789]
        #expect(try await edits(video, events: [first], options: automatic).isEmpty)
        #expect(try await edits(video, events: [last], options: automatic).isEmpty)
        let early = ScreenVideoEvent(t: 750_000_000, kind: .action, action: last.action)
        #expect(try await edits(video, events: [first, early], options: automatic).isEmpty)
        let observed = try await edits(video, events: gestures, options: automatic)
        #expect(observed == [1_500_000_123..<7_499_999_789])

        let middle = ScreenVideoEvent(t: 4_000_000_000, kind: .action, action: last.action)
        #expect(try await edits(video, events: [first, middle, last], options: automatic).isEmpty)
        var two = video
        two.observedPauses = [1_000_000_000..<3_500_000_000, 4_500_000_000..<8_000_000_000]
        #expect(try await edits(two, events: gestures, options: automatic).isEmpty)
        #expect(try await edits(two, events: [last, middle, first], options: automatic).count == 2)
        let typing = ScreenVideoEvent(t: middle.t, kind: .action, action: .init(name: "type", driver: .agent))
        #expect(try await edits(two, events: [first, typing, last], options: automatic).isEmpty)

        var explicit = automatic
        explicit.confirmedPauses = [3_000_000_000..<6_000_000_000]
        let marked = try await edits(video, events: gestures, options: explicit)
        #expect(marked == [3_500_000_000..<5_500_000_000])

        let speech = ScreenVideoEvent(t: 3_500_000_000, kind: .speech, speech: .init(text: "Next", endT: 5_500_000_000))
        let spoken = try await edits(video, events: [first, speech, last], options: automatic)
        #expect(spoken == [1_500_000_123..<3_000_000_000, 6_000_000_000..<7_499_999_789])
        // Recorded sound that cannot be read proves nothing silent: the timing stays.
        video.sound = .recorded(.init(
            file: "audio.m4a", startNanoseconds: 0, codec: .aac, sampleRate: 48_000, channels: 2,
            byteCount: 128_000, durationNanoseconds: 8_000_000_000
        ))
        #expect(try await edits(video, events: gestures, options: automatic).isEmpty)
        // Sound asked for and never given leaves a silent movie, edited like one without sound.
        video.sound = .unavailable(.captureFailed)
        #expect(try await edits(video, events: gestures, options: automatic) == observed)
    }

    @Test("Only a confirmed pause with continuous pictures shortens a VFR movie", .timeLimit(.minutes(1)))
    func confirmedPause() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (recording, line, original) = try await Self.makeRecording(in: folder)
        var video = recording
        let file = folder.appendingPathComponent("segment.mp4")
        let timeline = folder.appendingPathComponent(video.timeline)
        let size = try #require(video.segments.first?.pixelSize)
        video.captions = [.init(text: "Next", start: 8_000_000_000, end: 9_000_000_000)]
        var options = DaemonCaptureExportOptions(mode: .smart, minimumPause: 5_000_000_000, context: 1_500_000_000)
        let unconfirmed = try await DaemonVideoEdits.plan(video, directory: folder, options: options)
        #expect(unconfirmed?.edits == [])
        options.confirmedPauses = [0 ..< 8_000_000_000]
        let folded = try await DaemonVideoEdits.plan(video, directory: folder, options: options, foldable: true)
        #expect(folded?.edits == [])
        let plan = try await DaemonVideoEdits.plan(video, directory: folder, options: options)
        #expect(plan?.outputDuration == 5_000_000_000)
        let timing = options.timing(plan)
        let captions = DaemonVideoCaptions.media(video.captions ?? [])
        #expect(timing.subtitles(captions) == [VideoCaption(text: "Next", start: 3, end: 4)])
        let output = folder.appendingPathComponent("edited.mp4")
        let export = try await DaemonVideoPlainExporter.export(
            captureID: "example", video: video, directory: folder, codec: .h264,
            captions: captions, timing: timing, to: output
        )
        let movie = AVURLAsset(url: output)
        let duration = try await movie.load(.duration)
        #expect(duration.seconds == 5)
        #expect(export.durationNanoseconds == 5_000_000_000)
        #expect(try Data(contentsOf: file) == original)
        #expect(try Data(contentsOf: timeline) == line)

        video.interruptions = [.init(startNanoseconds: 4_000_000_000, durationNanoseconds: 1_000_000_000, code: "lost")]
        let interrupted = try await DaemonVideoEdits.plan(video, directory: folder, options: options)
        #expect(interrupted?.edits == [])
        video.interruptions = nil
        try (line + Data("{".utf8)).write(to: timeline)
        let truncated = try await DaemonVideoEdits.plan(video, directory: folder, options: options)
        #expect(truncated?.edits == [])

        let otherFile = ScreenVideoEvent(t: 0, kind: .segment, panel: "panel-0", file: "other.mp4", pixelSize: size)
        try JSONEncoder().encode(otherFile).write(to: timeline)
        let mismatched = try await DaemonVideoEdits.plan(video, directory: folder, options: options)
        #expect(mismatched?.edits == [])

        try await Self.checkHiddenSpeech(in: video, folder: folder, segment: line)
    }

    /// Reuse the same VFR pictures. Exactly two seconds separate each piece of evidence.
    /// Only the middle phrase is in the manifest. The last one has no observed end.
    private static func checkHiddenSpeech(in source: DaemonCaptureManifest.Video, folder: URL, segment: Data) async throws {
        var video = source
        video.captions = [.init(text: "Next", start: 4_250_000_000, end: 4_500_000_000)]
        let first = ScreenVideoEvent(t: 2_000_000_000, kind: .speech, speech: .init(text: "Go", endT: 2_250_000_000))
        let last = ScreenVideoEvent(t: 6_500_000_000, kind: .speech, speech: .init(text: "Stop"))
        var timeline = segment
        for event in [first, last] {
            timeline.append(try JSONEncoder().encode(event))
            timeline.append(10)
        }
        try timeline.write(to: folder.appendingPathComponent(video.timeline))

        for mode in [VideoEditPlan.Mode.original, .smart, .accelerated, .highlights] {
            let options = DaemonCaptureExportOptions(
                captions: false, mode: mode, confirmedPauses: [0 ..< 10_000_000_000]
            )
            let result = try await DaemonVideoEdits.plan(video, directory: folder, options: options)
            if mode == .original {
                #expect(result == nil)
                continue
            }
            let plan = try #require(result)
            #expect(plan.edits.map(\.source) == [
                500_000_000..<1_500_000_000,
                2_750_000_000..<3_750_000_000,
                5_000_000_000..<6_000_000_000,
            ], "Hidden speech in \(mode)")
            let remaining = try #require(plan.outputTime(last.t))
            #expect(plan.outputDuration - remaining == 3_500_000_000)
        }
    }
}
#endif
