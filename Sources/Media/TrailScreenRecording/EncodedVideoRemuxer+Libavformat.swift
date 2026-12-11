#if os(Linux)
    import CTrailFFmpeg
    import Foundation
    import TrailRuntime

    extension EncodedVideoRemuxer {
        /// Copies every access unit of `files`, in order, into `file` (a regular MP4 with its index
        /// up front); the last one lasts up to `endNanoseconds` on the video's clock. A failed join
        /// leaves no file behind.
        package static func concatenate(
            _ files: [URL],
            endNanoseconds: UInt64,
            audio: ExportAudio? = nil,
            to file: URL
        ) throws -> Result {
            let job = try LibavformatRemux(library: FFmpegMuxerLibrary.shared.get(), file: file, audio: audio)
            do {
                for url in files {
                    try job.append(url)
                }
                return try job.finish(endNanoseconds: endNanoseconds)
            } catch {
                job.abandon()
                removeFailedExport(file)
                throw error
            }
        }

        private static func removeFailedExport(_ file: URL) {
            guard FileManager.default.fileExists(atPath: file.path) else { return }
            do {
                try FileManager.default.removeItem(at: file)
            } catch {
                MediaLog.recording.debug(
                    "Failed video join could not be removed; file=\(file.lastPathComponent, privacy: .private) cause=\(error: error)"
                )
            }
        }
    }

    /// One join: the output takes the first segment's stream as is; each next segment must carry the
    /// same picture and decoder configuration, so the copied access units stay decodable. One access
    /// unit is held back until the next arrives, so each lasts exactly until the next one (the
    /// segments' own durations are not kept by every demuxer) and the last until the video's end.
    private final class LibavformatRemux {
        private struct Picture: Equatable {
            let codec: AVCodecID
            let width: Int32
            let height: Int32
            let configuration: Data
        }

        private let library: FFmpegMuxerLibrary
        private let file: URL
        private var output: UnsafeMutablePointer<AVFormatContext>?
        private var outputStream: UnsafeMutablePointer<AVStream>?
        private var packet: UnsafeMutablePointer<AVPacket>?
        private var pending: UnsafeMutablePointer<AVPacket>?
        private var pendingDecodeTime: Int64?
        private var picture: Picture?
        private var frames: UInt64 = 0
        private let audio: ExportAudio?
        private var audioCopy: ExportAudioCopy?

        init(library: FFmpegMuxerLibrary, file: URL, audio: ExportAudio?) throws {
            self.library = library
            self.file = file
            self.audio = audio
            var output: UnsafeMutablePointer<AVFormatContext>?
            let status = library.api.avformat_alloc_output_context2(&output, nil, "mp4", file.path)
            guard status >= 0, let output else { throw failure(status, "open an MP4 muxer") }
            self.output = output
            guard let packet = library.api.av_packet_alloc(), let pending = library.api.av_packet_alloc() else {
                throw TrailError(code: .hostTransportUnavailable, message: "FFmpeg could not allocate a video packet.")
            }
            self.packet = packet
            self.pending = pending
        }

        deinit {
            abandon()
            if packet != nil { library.api.av_packet_free(&packet) }
            if pending != nil { library.api.av_packet_free(&pending) }
        }

        func append(_ url: URL) throws {
            let api = library.api
            guard let output, let packet, let pending else { throw closedError() }
            var input: UnsafeMutablePointer<AVFormatContext>?
            var status = api.avformat_open_input(&input, url.path, nil, nil)
            guard status >= 0, let opened = input else { throw failure(status, "open a video segment") }
            defer { api.avformat_close_input(&input) }
            status = api.avformat_find_stream_info(opened, nil)
            guard status >= 0 else { throw failure(status, "read a video segment's stream") }
            guard opened.pointee.nb_streams == 1,
                  let stream = opened.pointee.streams[0],
                  let parameters = stream.pointee.codecpar,
                  parameters.pointee.codec_type == AVMEDIA_TYPE_VIDEO
            else {
                throw TrailError(code: .protocolMismatch, message: "A video segment does not hold exactly one video track.")
            }

            let segmentPicture = Picture(
                codec: parameters.pointee.codec_id,
                width: parameters.pointee.width,
                height: parameters.pointee.height,
                configuration: parameters.pointee.extradata.map {
                    Data(bytes: $0, count: Int(parameters.pointee.extradata_size))
                } ?? Data()
            )
            if let picture {
                guard picture == segmentPicture else {
                    throw TrailError(
                        code: .capabilityUnavailable,
                        message: "The video changes its picture partway (a turn or an encoder restart); exporting it without a frame needs re-encoding, which only macOS does.",
                        details: [.init(key: "capability", value: "screenVideoExport")]
                    )
                }
            } else {
                try openOutput(output, copying: parameters, timeBase: stream.pointee.time_base)
                picture = segmentPicture
            }
            guard let outputStream else { throw closedError() }

            let inputTimeBase = stream.pointee.time_base
            let outputTimeBase = outputStream.pointee.time_base
            while true {
                status = api.av_read_frame(opened, packet)
                if status == TRAIL_AVERROR_EOF { break }
                guard status >= 0 else { throw failure(status, "read a video segment") }
                defer { api.av_packet_unref(packet) }

                let decodeTime = packet.pointee.dts != TRAIL_AV_NOPTS_VALUE ? packet.pointee.dts : packet.pointee.pts
                guard decodeTime != TRAIL_AV_NOPTS_VALUE else {
                    MediaLog.recording.debug("Skipped a recorded access unit without a timestamp while joining segments")
                    continue
                }
                let outputDecodeTime = api.av_rescale_q(decodeTime, inputTimeBase, outputTimeBase)
                if let pendingDecodeTime, outputDecodeTime <= pendingDecodeTime {
                    // Segments never overlap on the video's clock; a repeat would break the file.
                    MediaLog.recording.debug("Skipped a recorded access unit that does not move the clock forward")
                    continue
                }
                let presentation = packet.pointee.pts != TRAIL_AV_NOPTS_VALUE ? packet.pointee.pts : decodeTime
                packet.pointee.pts = api.av_rescale_q(presentation, inputTimeBase, outputTimeBase)
                packet.pointee.dts = outputDecodeTime
                packet.pointee.duration = api.av_rescale_q(packet.pointee.duration, inputTimeBase, outputTimeBase)
                packet.pointee.stream_index = 0
                packet.pointee.pos = -1
                if let pendingDecodeTime {
                    try writePending(output, pending, duration: outputDecodeTime - pendingDecodeTime)
                }
                api.av_packet_move_ref(pending, packet)
                pendingDecodeTime = outputDecodeTime
            }
        }

        /// Writes the held access unit with `duration` (in the output's time base) and empties it.
        private func writePending(
            _ output: UnsafeMutablePointer<AVFormatContext>,
            _ pending: UnsafeMutablePointer<AVPacket>,
            duration: Int64
        ) throws {
            pending.pointee.duration = max(1, duration)
            let decodeTime = pending.pointee.dts
            let status = library.api.av_interleaved_write_frame(output, pending)
            library.api.av_packet_unref(pending)
            pendingDecodeTime = nil
            guard status >= 0 else { throw failure(status, "write a joined video sample") }
            frames += 1
            if let audioCopy, let stream = outputStream {
                let time = library.api.av_rescale_q(decodeTime, stream.pointee.time_base, AVRational(num: 1, den: 1_000_000_000))
                try audioCopy.copy(upTo: UInt64(max(0, time)), into: output)
            }
        }

        func finish(endNanoseconds: UInt64) throws -> EncodedVideoRemuxer.Result {
            let api = library.api
            guard let output, let pending, let picture, let stream = outputStream else { throw closedError() }
            if let pendingDecodeTime {
                let end = api.av_rescale_q(
                    Int64(min(endNanoseconds, UInt64(Int64.max))),
                    AVRational(num: 1, den: 1_000_000_000),
                    stream.pointee.time_base
                )
                // A stop before the last unit's own end keeps the unit's recorded duration.
                try writePending(output, pending, duration: max(end - pendingDecodeTime, pending.pointee.duration))
            }
            guard frames > 0 else {
                throw TrailError(code: .invalidArgument, message: "The video has no recorded frames to export.")
            }
            try audioCopy?.finish(endNanoseconds: endNanoseconds, into: output)
            audioCopy = nil
            var status = api.av_write_trailer(output)
            guard status >= 0 else { throw failure(status, "finish the exported video") }
            status = api.avio_closep(&output.pointee.pb)
            guard status >= 0 else { throw failure(status, "close the exported video") }
            api.avformat_free_context(output)
            self.output = nil
            outputStream = nil

            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            return EncodedVideoRemuxer.Result(
                width: Int(picture.width),
                height: Int(picture.height),
                frames: frames,
                byteCount: (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            )
        }

        /// Frees the muxer without a trailer; the caller removes the partial file.
        func abandon() {
            guard let output else { return }
            if output.pointee.pb != nil {
                let status = library.api.avio_closep(&output.pointee.pb)
                if status < 0 {
                    MediaLog.recording.debug(
                        "Abandoned video join did not close its file; cause=\(library.describe(status), privacy: .private)"
                    )
                }
            }
            library.api.avformat_free_context(output)
            self.output = nil
            outputStream = nil
        }

        private func openOutput(
            _ output: UnsafeMutablePointer<AVFormatContext>,
            copying parameters: UnsafeMutablePointer<AVCodecParameters>,
            timeBase: AVRational
        ) throws {
            let api = library.api
            guard let stream = api.avformat_new_stream(output, nil), let streamParameters = stream.pointee.codecpar else {
                throw TrailError(code: .hostTransportUnavailable, message: "FFmpeg could not add the exported video stream.")
            }
            var status = api.avcodec_parameters_copy(streamParameters, parameters)
            guard status >= 0 else { throw failure(status, "copy the video stream's parameters") }
            // The segment's tag stays valid in MP4, but letting the muxer pick keeps it consistent.
            streamParameters.pointee.codec_tag = 0
            stream.pointee.time_base = timeBase
            outputStream = stream
            // The sound joins before the header: its stream is part of it.
            if let audio { audioCopy = ExportAudioCopy.attach(audio, library: library, to: output) }
            status = api.avio_open(&output.pointee.pb, file.path, AVIO_FLAG_WRITE)
            guard status >= 0 else { throw failure(status, "create the exported video file") }
            var options: OpaquePointer?
            defer { api.av_dict_free(&options) }
            // A plain MP4 with its index first: it opens and seeks at once in any player.
            _ = api.av_dict_set(&options, "movflags", "faststart", 0)
            status = api.avformat_write_header(output, &options)
            guard status >= 0 else { throw failure(status, "write the exported video header") }
            outputStream = stream
        }

        private func closedError() -> TrailError {
            TrailError(code: .internal, message: "The video join is already closed.")
        }

        private func failure(_ status: Int32, _ step: String) -> TrailError {
            TrailError(
                code: .hostTransportUnavailable,
                message: "libavformat could not \(step): \(library.describe(status)) (\(status)).",
                details: [.init(key: "capability", value: "screenVideoExport")]
            )
        }
    }
#endif
