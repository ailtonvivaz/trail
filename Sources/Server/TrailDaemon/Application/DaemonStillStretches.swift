import Foundation
import TrailLogging
import TrailRuntime
import TrailVideoTiming

#if canImport(TrailMedia)
import TrailMedia
import TrailScreenRecording
#endif

/// A video's still stretches for its exports and its live preview. A recording finds them as it
/// records (`ScreenVideoStillness`); a video recorded without them is read from its files once,
/// one at a time, and the result kept in its manifest.
enum DaemonStillStretches {
    private static let logger = TrailLogger(.daemon, "captures")

    /// The time map an export of `video` plays through, `handling` its still stretches. Nil when the
    /// video plays as recorded.
    static func timeMap(
        _ video: DaemonCaptureManifest.Video, stretches: [ScreenVideoStretch]?, handling: StillStretchHandling
    ) -> VideoTimeMap? {
        guard let duration = video.durationNanoseconds, let stretches else { return nil }
        let map = VideoTimeMap(duration: duration, stillStretches: stretches.map(\.range), handling: handling)
        return map.edits.isEmpty ? nil : map
    }

    /// Reads the still stretches of a stopped video from its files. Nil when the video cannot be read
    /// (logged): it then plays as recorded.
    static func read(_ video: DaemonCaptureManifest.Video, directory: URL, captureID: String) async -> [ScreenVideoStretch]? {
        guard let duration = video.durationNanoseconds, !video.segments.isEmpty else { return nil }
        #if canImport(TrailMedia)
        let segments = video.segments.map {
            VideoFileStillness.Segment(
                url: directory.appendingPathComponent($0.file), panel: $0.panel, startNanoseconds: $0.startNanoseconds
            )
        }
        let sound: (url: URL, startNanoseconds: UInt64)? = if case let .recorded(track) = video.sound {
            (directory.appendingPathComponent(track.file), track.startNanoseconds)
        } else {
            nil
        }
        do {
            return try await VideoExportQueue.run {
                try await VideoFileStillness.stretches(
                    segments: segments, sound: sound, report: video.sound, durationNanoseconds: duration
                )
            }
        } catch {
            logger.debug(
                "Still stretches not read; the video plays as recorded",
                ["capture": .id(captureID), "error.type": .type(of: error)]
            )
            return nil
        }
        #else
        return nil
        #endif
    }
}

extension DaemonApplication {
    /// The still stretches of a stopped video: its manifest's, else read from its files (and kept in
    /// the manifest when the Capture is the gallery's). A read already running for it is joined.
    func stillStretches(_ status: DaemonCaptureStatus) async -> [ScreenVideoStretch]? {
        guard let video = status.manifest.video, video.durationNanoseconds != nil else { return nil }
        if let known = video.stillStretches { return known }
        let captureID = status.manifest.id
        let inGallery = status.directory.standardizedFileURL == captureStore.folder(captureID).standardizedFileURL
        guard inGallery else {
            return await DaemonStillStretches.read(video, directory: status.directory, captureID: captureID)
        }
        if let running = stillStretchReads[captureID] { return await running.value }
        let task = Task { await DaemonStillStretches.read(video, directory: status.directory, captureID: captureID) }
        stillStretchReads[captureID] = task
        let found = await task.value
        stillStretchReads[captureID] = nil
        if let found {
            updateCapture(captureID) { $0.video?.stillStretches = found }
        }
        return found
    }

    /// Reads, one after another in the background, the still stretches of the gallery's stopped
    /// videos that have none yet, so their preview can show the edit. The `captures` topic tells
    /// clients as each one is kept.
    func readMissingStillStretches(_ statuses: [DaemonCaptureStatus]) {
        let missing = statuses.filter {
            $0.phase != .recording && $0.manifest.kind == .video
                && $0.manifest.video?.durationNanoseconds != nil && $0.manifest.video?.stillStretches == nil
                && stillStretchReads[$0.manifest.id] == nil && !stillStretchBacklog.contains($0.manifest.id)
        }
        guard !missing.isEmpty else { return }
        stillStretchBacklog.formUnion(missing.map(\.manifest.id))
        let previous = stillStretchBackfill
        stillStretchBackfill = Task(priority: .utility) {
            await previous?.value
            for status in missing {
                guard !Task.isCancelled else { return }
                _ = await self.stillStretches(status)
                self.stillStretchBacklog.remove(status.manifest.id)
            }
        }
    }
}
