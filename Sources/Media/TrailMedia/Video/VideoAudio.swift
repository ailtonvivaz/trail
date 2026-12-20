import AVFoundation
import TrailVideoTiming

/// The device's sound of a video as the movie and the exports use it: one file on the video's
/// clock, laid at its start and cut at the video's end. A sound that cannot be read is dropped
/// (and logged); it never fails the video.
public enum VideoAudio {
    /// Lays the sound file on `composition` as an audio track at `startNanoseconds`, cut at `end`.
    /// Throws when the file has no audio or starts after the end.
    static func insert(
        file: URL,
        startNanoseconds: UInt64,
        before end: CMTime,
        into composition: AVMutableComposition
    ) async throws {
        let asset = AVURLAsset(url: file)
        guard let source = try await asset.loadTracks(withMediaType: .audio).first else {
            throw FramedVideoExporter.Failure.noMedia
        }
        let range = try await source.load(.timeRange)
        let start = CMTime(value: CMTimeValue(startNanoseconds), timescale: 1_000_000_000)
        guard (start < end), (range.duration > .zero) else { throw FramedVideoExporter.Failure.noMedia }
        let length = CMTimeMinimum(range.duration, CMTimeSubtract(end, start))
        guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw FramedVideoExporter.Failure.writer("audio track") }
        try track.insertTimeRange(CMTimeRange(start: range.start, duration: length), of: source, at: start)
    }
}

/// Carries a video's sound into an export: decodes the file laid on the video's clock to PCM and
/// writes it as AAC-LC, 48 kHz stereo, interleaved with the picture by the caller (`pump` after
/// each picture, `drain` at the end). A failure at any point drops the sound, keeps the video and
/// logs the cause.
public final class VideoAudioTrackWriter {
    private let reader: AVAssetReader
    private let output: AVAssetReaderAudioMixOutput
    private let input: AVAssetWriterInput
    private let name: String
    private var pending: CMSampleBuffer?
    public private(set) var isFinished = false

    private init(reader: AVAssetReader, output: AVAssetReaderAudioMixOutput, input: AVAssetWriterInput, name: String) {
        self.reader = reader
        self.output = output
        self.input = input
        self.name = name
    }

    /// Opens the sound and adds its input to `writer`; call before `writer.startWriting()`. Nil
    /// (logged) when the sound cannot be used: the export then has no sound.
    public static func attach(
        file: URL,
        startNanoseconds: UInt64,
        endNanoseconds: UInt64,
        timeMap: VideoTimeMap? = nil,
        to writer: AVAssetWriter
    ) async -> VideoAudioTrackWriter? {
        let name = file.lastPathComponent
        do {
            let composition = AVMutableComposition()
            try await VideoAudio.insert(
                file: file,
                startNanoseconds: startNanoseconds,
                before: CMTime(value: CMTimeValue(endNanoseconds), timescale: 1_000_000_000),
                into: composition
            )
            timeMap?.apply(to: composition)
            let tracks = try await composition.loadTracks(withMediaType: .audio)
            let reader = try AVAssetReader(asset: composition)
            let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            guard reader.canAdd(output) else { throw FramedVideoExporter.Failure.writer("audio reader") }
            reader.add(output)
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 128_000,
            ])
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else { throw FramedVideoExporter.Failure.writer("audio input") }
            guard reader.startReading() else {
                throw reader.error ?? FramedVideoExporter.Failure.writer("audio reading")
            }
            writer.add(input)
            return VideoAudioTrackWriter(reader: reader, output: output, input: input, name: name)
        } catch {
            MediaLog.render.debug(
                "Video export without sound file=\(name, privacy: .private) error=\(error: error)"
            )
            return nil
        }
    }

    /// Writes the sound that lies up to `limit` on the video's clock, as far as the writer takes it.
    public func pump(upTo limit: CMTime) {
        guard !isFinished else { return }
        while input.isReadyForMoreMediaData {
            guard let sample = pending ?? output.copyNextSampleBuffer() else {
                finish()
                return
            }
            pending = nil
            if CMSampleBufferGetPresentationTimeStamp(sample) > limit {
                pending = sample
                return
            }
            guard input.append(sample) else {
                dropAfterRefusedAppend()
                return
            }
        }
    }

    /// Writes the rest of the sound. `subtitles` is written alongside: the writer holds the sound
    /// until the subtitle track has samples past it, so draining one before the other would wait
    /// forever.
    public nonisolated(nonsending) func drain(alongside subtitles: VideoCaptionTrackWriter? = nil) async throws {
        while !isFinished {
            pump(upTo: .positiveInfinity)
            subtitles?.pump()
            if !isFinished { try await Task.sleep(for: .milliseconds(5)) }
        }
    }

    /// Stops reading after the export failed or was cancelled.
    public func cancel() {
        guard !isFinished else { return }
        reader.cancelReading()
        pending = nil
        isFinished = true
    }

    private func finish() {
        if reader.status == .failed {
            MediaLog.render.debug(
                "Video export sound cut short file=\(name, privacy: .private) error=\(error: reader.error ?? FramedVideoExporter.Failure.noMedia)"
            )
        }
        input.markAsFinished()
        isFinished = true
    }

    private func dropAfterRefusedAppend() {
        MediaLog.render.debug(
            "Video export sound dropped: writer refused an audio sample file=\(name, privacy: .private)"
        )
        reader.cancelReading()
        pending = nil
        input.markAsFinished()
        isFinished = true
    }
}
