import Foundation
import TrailRuntime

/// One access unit as the host's segment writer takes it: AVCC framing, timed on the video's clock.
struct EncodedVideoSample {
    let payload: Data
    let isKeyframe: Bool
    let presentationNanoseconds: UInt64
    let durationNanoseconds: UInt64
}

/// What a segment writer did with one sample.
enum EncodedVideoSampleWrite {
    case written
    /// Refused without ending the segment (a writer not ready, a buffer that could not be built).
    case skipped
    /// The writer failed; the segment ends.
    case failed(TrailError)
}

/// Writes one passthrough H.264 or HEVC segment into a fragmented MP4 without decoding or
/// re-encoding: every access unit is written directly on the video's monotonic clock, with a
/// one-sample lookahead so each sample (including a still screen's lone keyframe) carries its
/// exact variable-frame-rate duration.
///
/// The timing, the checks and the counts live here, the same on every host; the file itself is
/// written by the host's `EncodedVideoSegmentWriter` (`AVAssetWriter` on the Mac, libavformat on
/// Linux). Confined to its owning recorder actor; never accessed concurrently.
package final class EncodedScreenVideoTrack {
    package struct Statistics: Sendable, Hashable {
        package var writtenFrames: UInt64 = 0
        package var skippedFrames: UInt64 = 0
        package var writtenBytes: UInt64 = 0
    }

    private struct PendingSample {
        let payload: Data
        let isKeyframe: Bool
        let presentationNanoseconds: UInt64
    }

    private static let minimumSampleDurationNanoseconds: UInt64 = 1_000_000

    package let url: URL
    package let codec: ScreenStreamCodec
    package let visibleSize: ScreenPixelSize
    package let configurationData: Data
    private let startNanoseconds: UInt64
    private let nalUnitHeaderLength: Int
    private let writer: EncodedVideoSegmentWriter

    private var pending: PendingSample?
    private var lastAcceptedPresentation: UInt64?
    private var lastWrittenEnd: UInt64?
    private var statistics = Statistics()
    private var failedError: TrailError?
    private var finished = false

    package init(
        url: URL,
        codec: ScreenStreamCodec,
        configurationData: Data,
        visibleSize: ScreenPixelSize?,
        startNanoseconds: UInt64
    ) throws {
        let parameterSets = try EncodedVideoConfiguration.parameterSets(
            codec: codec,
            configurationData: configurationData
        )
        writer = try EncodedVideoSegmentWriter(
            url: url,
            codec: codec,
            configurationData: configurationData,
            visibleSize: visibleSize
        )
        self.url = url
        self.codec = codec
        self.visibleSize = writer.visibleSize
        self.configurationData = configurationData
        self.startNanoseconds = startNanoseconds
        nalUnitHeaderLength = parameterSets.nalUnitHeaderLength
    }

    package var failure: TrailError? { failedError }

    /// Admits one compressed AVCC access unit; flushes the previously held sample with its exact
    /// duration (`newPTS - previousPTS`). Returns any terminal writer error.
    @discardableResult
    package func append(payload: Data, isKeyframe: Bool, capturedAtMonotonicNanoseconds: UInt64) -> TrailError? {
        guard !finished else { return failedError }
        if let failedError { return failedError }
        guard EncodedVideoConfiguration.containsOnlyBoundedNALUnits(
            payload,
            headerLength: nalUnitHeaderLength
        ) else {
            statistics.skippedFrames &+= 1
            MediaLog.recording.debug("Skipped malformed AVCC access unit in video recording")
            return nil
        }

        let time = presentationNanoseconds(capturedAtMonotonicNanoseconds)
        if let lastAcceptedPresentation, time <= lastAcceptedPresentation {
            statistics.skippedFrames &+= 1
            return nil
        }

        if let previous = pending {
            let duration = max(Self.minimumSampleDurationNanoseconds, time - previous.presentationNanoseconds)
            if let error = write(previous, durationNanoseconds: duration) {
                return error
            }
        }
        pending = PendingSample(payload: payload, isKeyframe: isKeyframe, presentationNanoseconds: time)
        lastAcceptedPresentation = time
        return nil
    }

    /// Flushes the last held sample (giving it duration up to `stopNanoseconds`) and closes the
    /// fragmented MP4 cleanly; a segment without a written sample leaves no file.
    nonisolated(nonsending) package func finish(stopNanoseconds: UInt64) async -> Statistics {
        guard !finished else { return statistics }
        finished = true

        let stop = presentationNanoseconds(stopNanoseconds)
        if failedError == nil, let last = pending {
            pending = nil
            let duration = stop > last.presentationNanoseconds
                ? max(Self.minimumSampleDurationNanoseconds, stop - last.presentationNanoseconds)
                : Self.minimumSampleDurationNanoseconds
            _ = write(last, durationNanoseconds: duration)
        } else {
            pending = nil
        }

        if statistics.writtenFrames > 0 {
            let end = max(stop, lastWrittenEnd ?? stop)
            if let error = await writer.finish(endNanoseconds: end) {
                failedError = failedError ?? error
                MediaLog.recording.debug(
                    "Encoded video segment did not close cleanly; file=\(self.url.lastPathComponent, privacy: .private) cause=\(error: error)"
                )
            }
        } else {
            writer.cancel()
            removePartialFile()
        }

        statistics.writtenBytes = fileSize()
        return statistics
    }

    private func write(_ sample: PendingSample, durationNanoseconds: UInt64) -> TrailError? {
        let outcome = writer.write(EncodedVideoSample(
            payload: sample.payload,
            isKeyframe: sample.isKeyframe,
            presentationNanoseconds: sample.presentationNanoseconds,
            durationNanoseconds: durationNanoseconds
        ))
        switch outcome {
        case .written:
            statistics.writtenFrames &+= 1
            lastWrittenEnd = sample.presentationNanoseconds + durationNanoseconds
            return nil
        case .skipped:
            statistics.skippedFrames &+= 1
            return nil
        case let .failed(error):
            statistics.skippedFrames &+= 1
            failedError = error
            MediaLog.recording.debug("Encoded video writer failed; cause=\(error: error)")
            return error
        }
    }

    /// Nanoseconds from the video's start, clamped at zero (a sample cannot precede the video).
    private func presentationNanoseconds(_ monotonic: UInt64) -> UInt64 {
        min(monotonic &- min(monotonic, startNanoseconds), UInt64(Int64.max))
    }

    private func fileSize() -> UInt64 {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            return (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        } catch {
            // No file is the normal end of an empty segment; anything else is worth a trace.
            if statistics.writtenFrames > 0 {
                MediaLog.recording.debug(
                    "Video segment size could not be read; file=\(self.url.lastPathComponent, privacy: .private) cause=\(error: error)"
                )
            }
            return 0
        }
    }

    private func removePartialFile() {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            MediaLog.recording.debug(
                "Empty video segment file could not be removed; file=\(self.url.lastPathComponent, privacy: .private) cause=\(error: error)"
            )
        }
    }
}
