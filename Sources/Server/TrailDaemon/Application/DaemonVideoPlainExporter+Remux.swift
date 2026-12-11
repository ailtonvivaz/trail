#if !canImport(AVFoundation)
    import Foundation
    import TrailLogging
    import TrailRuntime
    import TrailScreenRecording

    /// Exports a video without frame off the Mac by joining its recorded segments as they are
    /// (`EncodedVideoRemuxer`), no decoding or re-encoding. That is the whole video when nothing has
    /// to change in the picture: one picture size, already upright (Android records upright frames),
    /// kept in the codec it was recorded in (asking for another one needs the Mac). Anything else
    /// needs the Mac's re-encoding exporter, and says so.
    enum DaemonVideoPlainExporter {
        private static let logger = TrailLogger(.daemon, "captures")

        static func export(
            captureID: String,
            video: DaemonCaptureManifest.Video,
            directory: URL,
            codec requested: DaemonVideoCodec?,
            rotateByHeldOrientation: Bool = false,
            to file: URL
        ) async throws -> DaemonVideoExport {
            let plan = try DaemonVideoExportPlan(
                captureID: captureID,
                video: video,
                directory: directory,
                rotateByHeldOrientation: rotateByHeldOrientation
            )
            let recordedCodecs = Set(plan.segments.map(\.codec))
            // Not asked: the codec it was recorded in, which is all a join can give.
            guard let recorded = recordedCodecs.first.flatMap(DaemonVideoCodec.init(rawValue:)),
                  recordedCodecs.count == 1,
                  requested == nil || requested == recorded
            else {
                throw needsReencoding(
                    captureID: captureID,
                    "The video was recorded as \(recordedCodecs.sorted().joined(separator: ", ")), and off the Mac it exports without re-encoding: ask for codec \(recordedCodecs.sorted().joined(separator: " or ")), or leave the codec out."
                )
            }
            guard plan.timeline.turns.allSatisfy({ $0.quarterTurns == 0 }) else {
                throw needsReencoding(
                    captureID: captureID,
                    "Part of the video must be turned upright, and off the Mac only an upright video exports (no re-encoding)."
                )
            }
            guard Set(plan.segments.map(\.pixelSize)).count == 1 else {
                throw needsReencoding(
                    captureID: captureID,
                    "The video changes size partway, and off the Mac only a video of one size exports (no re-encoding)."
                )
            }

            let joined = try EncodedVideoRemuxer.concatenate(
                plan.segments.map { directory.appendingPathComponent($0.file) },
                endNanoseconds: plan.durationNanoseconds,
                audio: ExportAudio(video.sound, directory: directory),
                to: file
            )
            logger.debug(
                "Video exported unframed by joining its segments",
                ["capture": .id(captureID), "frames": .public(joined.frames), "file": .private(file.lastPathComponent)]
            )
            return DaemonVideoExport(
                captureID: captureID,
                file: file,
                width: joined.width,
                height: joined.height,
                codec: recorded,
                durationNanoseconds: plan.durationNanoseconds,
                frames: joined.frames,
                byteCount: joined.byteCount
            )
        }

        private static func needsReencoding(captureID: String, _ message: String) -> TrailError {
            TrailError(
                code: .capabilityUnavailable,
                message: message,
                details: [
                    .init(key: "captureId", value: captureID),
                    .init(key: "capability", value: "screenVideoExport"),
                ]
            )
        }
    }
#endif
