import AVFoundation
import TrailVideoTiming

/// Failures callers can report without exposing the writer's file paths.
package enum VideoExportIssue: Error {
    case audio
    case captions
    case stalled
}

/// The video, sound and subtitle inputs share the movie writer's back pressure.
/// They are always serviced on the executor that owns the export.
struct VideoExportTracks {
    private typealias Failure = FramedVideoExporter.Failure

    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let audio: VideoAudioTrackWriter?
    private let captions: VideoCaptionTrackWriter?
    private let requireTracks: Bool

    nonisolated(nonsending) static func start(
        writer: AVAssetWriter, input: AVAssetWriterInput, video: VideoSource, subtitles: [VideoCaption],
        duration: UInt64, timing: VideoExportTiming
    ) async throws -> Self {
        let requireTracks = timing.requiresAllTracks
        let audio: VideoAudioTrackWriter?
        if let source = try await VideoAudio.source(in: video) {
            // Edits come only from a plan that kept every stretch with sound. Anything else
            // that maps time (an unknown mapping) cannot carry the sound with it.
            guard timing.map == nil || timing.map is VideoTimeMap else { throw VideoExportIssue.audio }
            // Sound inside a segment's own movie was never checked for silence.
            guard video.audio != nil || timing.edits.isEmpty else { throw VideoExportIssue.audio }
            audio = await VideoAudioTrackWriter.attach(
                file: video.folder.appendingPathComponent(source.file),
                startNanoseconds: source.startNanoseconds,
                endNanoseconds: timing.edits.isEmpty ? duration : timing.recordingDuration ?? duration,
                edits: timing.edits, to: writer
            )
            if audio == nil, requireTracks || video.audio == nil { throw VideoExportIssue.audio }
        } else {
            audio = nil
        }
        let captions = VideoCaptionTrackWriter.attach(subtitles, duration: Double(duration) / 1e9, to: writer)
        if requireTracks, !subtitles.isEmpty, captions == nil {
            audio?.cancel()
            throw VideoExportIssue.captions
        }
        guard writer.startWriting() else {
            audio?.cancel()
            throw writer.error ?? Failure.writer("start")
        }
        writer.startSession(atSourceTime: .zero)
        return Self(writer: writer, input: input, audio: audio, captions: captions, requireTracks: requireTracks)
    }

    nonisolated(nonsending) func waitForVideo() async throws {
        try Task.checkCancellation()
        var wait = VideoExportWait()
        while !input.isReadyForMoreMediaData {
            guard writer.status == .writing else { throw writer.error ?? Failure.writer("video input") }
            // The writer can need audio beyond the next picture to interleave a long
            // subtitle or buffered frames. Let each input's readiness set the limit.
            audio?.pump(upTo: .positiveInfinity)
            captions?.pump()
            try checkTracks()
            if !input.isReadyForMoreMediaData {
                try await wait.pause(audio: audio, captions: captions)
            }
        }
    }

    func wrotePicture(at time: CMTime) throws {
        audio?.pump(upTo: time + CMTime(value: 1, timescale: 1))
        captions?.pump()
        try checkTracks()
    }

    nonisolated(nonsending) func finish(at end: CMTime) async throws {
        input.markAsFinished()
        try await audio?.drain(alongside: captions)
        try await captions?.drain()
        try checkTracks()
        try Task.checkCancellation()
        writer.endSession(atSourceTime: end)
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure.writer("finish") }
    }

    private func checkTracks() throws {
        guard requireTracks else { return }
        if audio?.dropped == true { throw VideoExportIssue.audio }
        if captions?.dropped == true { throw VideoExportIssue.captions }
    }

    func cancel() {
        audio?.cancel()
        captions?.cancel()
        if writer.status == .writing { writer.cancelWriting() }
    }
}

/// Limit an unresponsive writer, never the time it takes to render or encode a movie.
/// Time asleep does not count. Any accepted sample restarts the wait.
struct VideoExportWait {
    private var lastProgress = SuspendingClock.now
    private var samples = (audio: 0, captions: 0)

    nonisolated(nonsending) mutating func pause(
        audio: VideoAudioTrackWriter? = nil, captions: VideoCaptionTrackWriter?
    ) async throws {
        let current = (audio?.samplesWritten ?? 0, captions?.samplesWritten ?? 0)
        if current != samples {
            samples = current
            lastProgress = .now
        } else if lastProgress.duration(to: .now) >= .seconds(15) {
            throw VideoExportIssue.stalled
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}
