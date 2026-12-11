#if os(Linux)
import CTrailFFmpeg
import Foundation
import Synchronization
import TrailLogging
import TrailRuntime

/// Owner of one recording's `audio.m4a` on Linux, as `ScreenAudioWriter` on the Mac: takes PCM from a
/// source on the source's own queue and writes it on the recording's clock, so the file lines up with
/// the video. PCM becomes AAC-LC 48 kHz stereo 128 kbps through FFmpeg's own `aac` encoder (libavcodec,
/// loaded at run time); a gap between blocks, or before the first one, is filled with silence
/// (`ScreenAudioGapPlanner`), and `finish` pads up to the video's end. An already encoded source (the
/// iPhone's AAC-ELD) is not written here: Linux reaches no iPhone.
///
/// Safe to call from any queue; calls are serialized.
package final class ScreenAudioWriter: Sendable {
    package static let fileName = "audio.m4a"
    package static let outputSampleRate = 48_000
    package static let outputChannels = 2
    package static let outputBitRate = 128_000
    /// Whether this host writes sound: FFmpeg's codecs and muxer load.
    package static var recordsSound: Bool {
        if case .success = FFmpegCodecLibrary.shared, case .success = FFmpegMuxerLibrary.shared { return true }
        return false
    }

    private let clockMap: ScreenAudioClockMap
    private let recordingClock: any RuntimeClock
    private let hostNow: @Sendable () -> UInt64
    private let state: Mutex<LibavcodecAudioTrack>

    /// - Parameters:
    ///   - directory: The recording's folder; the file is `audio.m4a` in it.
    ///   - timeline: The video's timeline, whose zero is the recording's zero.
    ///   - clock: The recording clock the timeline's zero is on.
    ///   - hostNow: Host uptime in nanoseconds; injectable for tests.
    package init(
        directory: URL,
        timeline: ScreenVideoTimeline,
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        hostNow: @escaping @Sendable () -> UInt64 = ScreenAudioHostTime.now
    ) {
        clockMap = ScreenAudioClockMap(zeroNanoseconds: timeline.startedAtMonotonicNanoseconds)
        recordingClock = clock
        self.hostNow = hostNow
        state = Mutex(LibavcodecAudioTrack(url: directory.appendingPathComponent(Self.fileName)))
    }

    /// Appends a block of interleaved PCM.
    package func appendPCM(_ block: ScreenAudioPCMBlock) {
        let offset = offset(forHost: block.hostNanoseconds)
        state.withLock { $0.appendPCM(block, offsetNanoseconds: offset) }
    }

    /// An AAC-ELD access unit (the iPhone's): not written on Linux; the sound is reported unavailable.
    package func appendEncoded(_: ScreenAudioEncodedUnit) {
        state.withLock { $0.abandon(reason: .captureFailed) }
    }

    /// The source cannot deliver (permission refused, OS too old): drops the file and makes `finish` report
    /// `reason`. A no-op once the writer has failed or finished.
    package func abandon(reason: ScreenVideoSoundUnavailableReason) {
        state.withLock { $0.abandon(reason: reason) }
    }

    /// The source failed after it had delivered sound: stops accepting input and keeps what was written;
    /// `finish` closes the file at the last sample. With nothing usable written it behaves like
    /// `abandon(reason: .captureFailed)`.
    package func markInterrupted() {
        state.withLock { $0.markInterrupted() }
    }

    /// Closes the file at the video's end (`endingAtOffset`, nanoseconds on the recording clock), padding
    /// with silence up to it. Idempotent: later calls return the first result.
    package func finish(endingAtOffset endOffsetNanoseconds: UInt64) async -> ScreenVideoSound {
        state.withLock { $0.finish(endOffsetNanoseconds: endOffsetNanoseconds) }
    }

    private func offset(forHost host: UInt64) -> UInt64 {
        // Both clocks read together, per block (the recording clock counts suspend, the host does not).
        let nowHost = hostNow()
        let nowRecording = recordingClock.now()
        return clockMap.offset(
            hostNanoseconds: host,
            nowHostNanoseconds: nowHost,
            nowRecordingNanoseconds: nowRecording
        )
    }
}

/// The track itself: encoder and muxer opened with the first block (or at the finish, for a silent
/// recording), samples handed to the encoder in 1024-frame AAC frames.
private struct LibavcodecAudioTrack {
    private enum Mode {
        case idle
        case open(LibavcodecAudioFile)
        case ended(ScreenVideoSound)
    }

    private let url: URL
    private var mode = Mode.idle
    private var planner = ScreenAudioGapPlanner(sampleRate: ScreenAudioWriter.outputSampleRate)
    private var wroteSound = false
    private var interrupted = false

    init(url: URL) {
        self.url = url
    }

    mutating func appendPCM(_ block: ScreenAudioPCMBlock, offsetNanoseconds: UInt64) {
        guard !interrupted, let file = openedFile() else { return }
        do {
            let samples = Self.stereo48k(block)
            guard !samples.isEmpty else { return }
            try writeSilence(frames: planner.silenceFrames(beforeBlockAt: offsetNanoseconds), into: file)
            try file.write(samples)
            planner.didWrite(frames: samples.count / ScreenAudioWriter.outputChannels)
            wroteSound = true
        } catch {
            fail(file, stage: "append-pcm", error: error)
        }
    }

    mutating func abandon(reason: ScreenVideoSoundUnavailableReason) {
        switch mode {
        case .ended:
            return
        case let .open(file):
            file.cancel()
        case .idle:
            break
        }
        removeFile(stage: "abandon")
        mode = .ended(.unavailable(reason))
    }

    mutating func markInterrupted() {
        switch mode {
        case .ended:
            return
        case .idle:
            abandon(reason: .captureFailed)
        case .open:
            guard wroteSound else {
                abandon(reason: .captureFailed)
                return
            }
            interrupted = true
            MediaLog.recording.debug("Screen audio source failed mid-recording; keeping what was written")
        }
    }

    mutating func finish(endOffsetNanoseconds: UInt64) -> ScreenVideoSound {
        if case let .ended(sound) = mode { return sound }
        // Nothing arrived (nothing played): the track is silence for the whole video.
        guard endOffsetNanoseconds > 0 || planner.framesWritten > 0, let file = openedFile() else {
            mode = .ended(.unavailable(.captureFailed))
            return .unavailable(.captureFailed)
        }
        do {
            if !interrupted {
                try writeSilence(frames: planner.paddingFrames(upTo: endOffsetNanoseconds), into: file)
            }
            let byteCount = try file.close()
            let sound = ScreenVideoSound.recorded(ScreenAudioTrack(
                file: ScreenAudioWriter.fileName,
                startNanoseconds: 0,
                codec: .aac,
                sampleRate: ScreenAudioWriter.outputSampleRate,
                channels: ScreenAudioWriter.outputChannels,
                byteCount: byteCount,
                durationNanoseconds: ScreenAudioGapPlanner.nanoseconds(
                    frames: planner.framesWritten,
                    sampleRate: ScreenAudioWriter.outputSampleRate
                )
            ))
            mode = .ended(sound)
            return sound
        } catch {
            fail(file, stage: "finish", error: error)
            if case let .ended(sound) = mode { return sound }
            return .unavailable(.captureFailed)
        }
    }

    /// The open file, opening it on first use; nil once the track ended or could not open.
    private mutating func openedFile() -> LibavcodecAudioFile? {
        switch mode {
        case let .open(file):
            return file
        case .ended:
            return nil
        case .idle:
            do {
                let file = try LibavcodecAudioFile(url: url)
                mode = .open(file)
                return file
            } catch {
                MediaLog.recording.debug("Screen audio file could not open", ["cause": .error(error)])
                mode = .ended(.unavailable(.captureFailed))
                return nil
            }
        }
    }

    private mutating func writeSilence(frames: Int, into file: LibavcodecAudioFile) throws {
        guard frames > 0 else { return }
        var remaining = frames
        // At most 10 s of silence per write, so a long gap does not hold one huge buffer.
        let chunk = ScreenAudioWriter.outputSampleRate * 10
        while remaining > 0 {
            let count = min(remaining, chunk)
            try file.write([Float](repeating: 0, count: count * ScreenAudioWriter.outputChannels))
            remaining -= count
        }
        planner.didWrite(frames: frames)
    }

    private mutating func fail(_ file: LibavcodecAudioFile, stage: StaticString, error: any Error) {
        MediaLog.recording.debug("Screen audio writer failed", ["stage": .public(stage), "cause": .error(error)])
        file.cancel()
        removeFile(stage: stage)
        mode = .ended(.unavailable(.captureFailed))
    }

    private func removeFile(stage: StaticString) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            MediaLog.recording.debug("Screen audio file could not be removed", ["stage": .public(stage), "cause": .error(error)])
        }
    }

    /// The block as interleaved Float32, 48 kHz stereo: int16 scaled, mono doubled, more channels
    /// mixed down to the first two, another rate resampled linearly.
    static func stereo48k(_ block: ScreenAudioPCMBlock) -> [Float] {
        let frames = block.frameCount
        let channels = block.channels
        guard frames > 0, channels > 0, block.sampleRate > 0 else { return [] }
        var stereo = [Float](repeating: 0, count: frames * 2)
        block.samples.withUnsafeBytes { raw in
            func sample(_ frame: Int, _ channel: Int) -> Float {
                let index = frame * channels + channel
                switch block.format {
                case .float32: return raw.load(fromByteOffset: index * 4, as: Float.self)
                case .int16: return Float(raw.load(fromByteOffset: index * 2, as: Int16.self)) / 32_768
                }
            }
            for frame in 0 ..< frames {
                stereo[frame * 2] = sample(frame, 0)
                stereo[frame * 2 + 1] = sample(frame, min(1, channels - 1))
            }
        }
        guard block.sampleRate != ScreenAudioWriter.outputSampleRate else { return stereo }
        let outputFrames = frames * ScreenAudioWriter.outputSampleRate / block.sampleRate
        guard outputFrames > 0 else { return [] }
        var resampled = [Float](repeating: 0, count: outputFrames * 2)
        let step = Double(block.sampleRate) / Double(ScreenAudioWriter.outputSampleRate)
        for frame in 0 ..< outputFrames {
            let position = Double(frame) * step
            let index = min(frames - 1, Int(position))
            let next = min(frames - 1, index + 1)
            let fraction = Float(position - Double(index))
            for channel in 0 ..< 2 {
                let a = stereo[index * 2 + channel], b = stereo[next * 2 + channel]
                resampled[frame * 2 + channel] = a + (b - a) * fraction
            }
        }
        return resampled
    }
}

/// `audio.m4a` being written: FFmpeg's `aac` encoder and the MP4 (`ipod`) muxer.
private final class LibavcodecAudioFile: @unchecked Sendable {
    private let codec: FFmpegCodecLibrary
    private let muxer: FFmpegMuxerLibrary
    private let url: URL
    private var context: UnsafeMutablePointer<AVCodecContext>?
    private var frame: UnsafeMutablePointer<AVFrame>?
    private var packet: UnsafeMutablePointer<AVPacket>?
    private var output: UnsafeMutablePointer<AVFormatContext>?
    private var stream: UnsafeMutablePointer<AVStream>?
    /// Interleaved stereo samples waiting for a whole AAC frame.
    private var pending: [Float] = []
    private var samplesSent: Int64 = 0
    private var frameSize = 1_024

    init(url: URL) throws {
        codec = try FFmpegCodecLibrary.shared.get()
        muxer = try FFmpegMuxerLibrary.shared.get()
        self.url = url
        do {
            try open()
        } catch {
            cancel()
            throw error
        }
    }

    deinit {
        cancel()
    }

    private func open() throws {
        let api = codec.api
        guard let encoder = api.avcodec_find_encoder_by_name("aac") else {
            throw TrailError(code: .capabilityUnavailable, message: "FFmpeg on this host has no AAC encoder.")
        }
        guard let context = api.avcodec_alloc_context3(encoder),
              let frame = api.av_frame_alloc(),
              let packet = api.av_packet_alloc()
        else {
            throw TrailError(code: .hostTransportUnavailable, message: "FFmpeg could not allocate the audio encoder.")
        }
        self.context = context
        self.frame = frame
        self.packet = packet
        context.pointee.sample_fmt = AV_SAMPLE_FMT_FLTP
        context.pointee.sample_rate = Int32(ScreenAudioWriter.outputSampleRate)
        context.pointee.bit_rate = Int64(ScreenAudioWriter.outputBitRate)
        context.pointee.time_base = AVRational(num: 1, den: Int32(ScreenAudioWriter.outputSampleRate))
        Self.setStereo(&context.pointee.ch_layout)
        // MP4 keeps the AudioSpecificConfig once, in its header (AV_CODEC_FLAG_GLOBAL_HEADER).
        context.pointee.flags |= 1 << 22
        try codec.check(api.avcodec_open2(context, encoder, nil), "open the AAC encoder")
        frameSize = context.pointee.frame_size > 0 ? Int(context.pointee.frame_size) : 1_024

        frame.pointee.format = AV_SAMPLE_FMT_FLTP.rawValue
        frame.pointee.sample_rate = context.pointee.sample_rate
        frame.pointee.nb_samples = Int32(frameSize)
        Self.setStereo(&frame.pointee.ch_layout)
        try codec.check(api.av_frame_get_buffer(frame, 0), "allocate the audio frame")

        var output: UnsafeMutablePointer<AVFormatContext>?
        try codec.check(muxer.api.avformat_alloc_output_context2(&output, nil, "ipod", url.path), "open an M4A muxer")
        self.output = output
        guard let output, let stream = muxer.api.avformat_new_stream(output, nil), let parameters = stream.pointee.codecpar else {
            throw TrailError(code: .hostTransportUnavailable, message: "FFmpeg could not add the audio stream.")
        }
        self.stream = stream
        try codec.check(api.avcodec_parameters_from_context(parameters, context), "describe the audio stream")
        stream.pointee.time_base = context.pointee.time_base
        try codec.check(muxer.api.avio_open(&output.pointee.pb, url.path, AVIO_FLAG_WRITE), "create the audio file")
        try codec.check(muxer.api.avformat_write_header(output, nil), "write the audio header")
    }

    private static func setStereo(_ layout: inout AVChannelLayout) {
        layout.order = AV_CHANNEL_ORDER_NATIVE
        layout.nb_channels = 2
        layout.u.mask = 0x3 // AV_CH_LAYOUT_STEREO: front left and right.
    }

    /// Encodes `samples` (interleaved stereo Float32) once whole frames gather.
    func write(_ samples: [Float]) throws {
        pending.append(contentsOf: samples)
        while pending.count >= frameSize * 2 {
            try encodeFrame(count: frameSize)
        }
    }

    private func encodeFrame(count: Int) throws {
        let api = codec.api
        guard let context, let frame else { throw closedError() }
        try codec.check(api.av_frame_make_writable(frame), "reuse the audio frame")
        frame.pointee.nb_samples = Int32(count)
        guard let left = frame.pointee.data.0, let right = frame.pointee.data.1 else { throw closedError() }
        left.withMemoryRebound(to: Float.self, capacity: count) { l in
            right.withMemoryRebound(to: Float.self, capacity: count) { r in
                for index in 0 ..< count {
                    l[index] = pending[index * 2]
                    r[index] = pending[index * 2 + 1]
                }
            }
        }
        pending.removeFirst(count * 2)
        frame.pointee.pts = samplesSent
        samplesSent += Int64(count)
        try codec.check(api.avcodec_send_frame(context, frame), "encode the audio")
        try drain()
    }

    private func drain() throws {
        let api = codec.api
        guard let context, let packet, let output, let stream else { throw closedError() }
        while true {
            let status = api.avcodec_receive_packet(context, packet)
            if status == TRAIL_AVERROR_EAGAIN || status == TRAIL_AVERROR_EOF { return }
            try codec.check(status, "receive an audio packet")
            packet.pointee.pts = muxer.api.av_rescale_q(packet.pointee.pts, context.pointee.time_base, stream.pointee.time_base)
            packet.pointee.dts = muxer.api.av_rescale_q(packet.pointee.dts, context.pointee.time_base, stream.pointee.time_base)
            packet.pointee.duration = muxer.api.av_rescale_q(packet.pointee.duration, context.pointee.time_base, stream.pointee.time_base)
            packet.pointee.stream_index = 0
            let written = muxer.api.av_write_frame(output, packet)
            api.av_packet_unref(packet)
            try codec.check(written, "write an audio packet")
        }
    }

    /// Encodes what is left (the last frame short), closes the file and returns its size.
    func close() throws -> UInt64 {
        guard let context, var output else { throw closedError() }
        if !pending.isEmpty {
            try encodeFrame(count: pending.count / 2)
        }
        try codec.check(codec.api.avcodec_send_frame(context, nil), "finish the AAC stream")
        try drain()
        try codec.check(muxer.api.av_write_trailer(output), "finish the audio file")
        try codec.check(muxer.api.avio_closep(&output.pointee.pb), "close the audio file")
        muxer.api.avformat_free_context(output)
        self.output = nil
        release()
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.size] as? NSNumber)?.uint64Value ?? 0
    }

    /// Frees everything without a trailer; the caller removes the partial file.
    func cancel() {
        if let output {
            if output.pointee.pb != nil {
                let status = muxer.api.avio_closep(&output.pointee.pb)
                if status < 0 {
                    MediaLog.recording.debug("Cancelled audio file did not close", ["cause": .private(codec.describe(status))])
                }
            }
            muxer.api.avformat_free_context(output)
            self.output = nil
        }
        release()
    }

    private func release() {
        let api = codec.api
        stream = nil
        if frame != nil { api.av_frame_free(&frame) }
        if packet != nil { api.av_packet_free(&packet) }
        if context != nil { api.avcodec_free_context(&context) }
    }

    private func closedError() -> TrailError {
        TrailError(code: .internal, message: "The audio file is already closed.")
    }
}
#endif
