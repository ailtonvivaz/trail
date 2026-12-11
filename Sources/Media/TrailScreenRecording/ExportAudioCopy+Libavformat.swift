#if os(Linux)
    import CTrailFFmpeg
    import Foundation
    import TrailRuntime

    /// A recording's sound to put in an export: its file (`audio.m4a`) and where its first sample
    /// lands on the video's clock.
    package struct ExportAudio: Sendable {
        package let file: URL
        package let startNanoseconds: UInt64

        package init(file: URL, startNanoseconds: UInt64) {
            self.file = file
            self.startNanoseconds = startNanoseconds
        }
    }

    /// Copies a recording's AAC track into an export as it is (no re-encoding), interleaved with the
    /// video by time: the stream is added before the export writes its header, then `copy(upTo:)`
    /// follows the video and `finish` writes the rest up to the video's end, cutting what runs past it.
    final class ExportAudioCopy {
        private let library: FFmpegMuxerLibrary
        private let startNanoseconds: UInt64
        private var input: UnsafeMutablePointer<AVFormatContext>?
        private var packet: UnsafeMutablePointer<AVPacket>?
        private var inputStreamIndex: Int32 = 0
        private var inputTimeBase = AVRational(num: 1, den: 1)
        private var outputStream: UnsafeMutablePointer<AVStream>?
        /// Read ahead and not yet written (its time on the video's clock).
        private var held: UInt64?
        private var ended = false

        /// Opens `audio.file` and adds its stream to `output` (before the header). Nil, logged, when the
        /// sound cannot be read: the export goes on without it, as on the Mac.
        static func attach(
            _ audio: ExportAudio,
            library: FFmpegMuxerLibrary,
            to output: UnsafeMutablePointer<AVFormatContext>
        ) -> ExportAudioCopy? {
            do {
                return try ExportAudioCopy(audio, library: library, output: output)
            } catch {
                MediaLog.recording.debug("Export without its sound; the audio file could not be read", ["cause": .error(error)])
                return nil
            }
        }

        private init(_ audio: ExportAudio, library: FFmpegMuxerLibrary, output: UnsafeMutablePointer<AVFormatContext>) throws {
            self.library = library
            startNanoseconds = audio.startNanoseconds
            let api = library.api
            var input: UnsafeMutablePointer<AVFormatContext>?
            try check(api.avformat_open_input(&input, audio.file.path, nil, nil), "open the audio file")
            self.input = input
            guard let opened = input else { throw failure("open the audio file") }
            try check(api.avformat_find_stream_info(opened, nil), "read the audio file's stream")
            var found: UnsafeMutablePointer<AVStream>?
            for index in 0 ..< Int(opened.pointee.nb_streams) {
                if let stream = opened.pointee.streams[index], stream.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_AUDIO {
                    found = stream
                    inputStreamIndex = Int32(index)
                    break
                }
            }
            guard let stream = found, let parameters = stream.pointee.codecpar else { throw failure("find the audio track") }
            inputTimeBase = stream.pointee.time_base
            guard let added = api.avformat_new_stream(output, nil), let addedParameters = added.pointee.codecpar else {
                throw failure("add the audio stream")
            }
            try check(api.avcodec_parameters_copy(addedParameters, parameters), "copy the audio stream's parameters")
            addedParameters.pointee.codec_tag = 0
            added.pointee.time_base = inputTimeBase
            outputStream = added
            guard let packet = api.av_packet_alloc() else { throw failure("allocate an audio packet") }
            self.packet = packet
        }

        deinit {
            close()
        }

        /// Writes the audio packets that start at or before `limit` (nanoseconds on the video's clock).
        func copy(upTo limit: UInt64, into output: UnsafeMutablePointer<AVFormatContext>) throws {
            let api = library.api
            guard let input, let packet, let outputStream else { return }
            while !ended {
                if held == nil {
                    let status = api.av_read_frame(input, packet)
                    if status == TRAIL_AVERROR_EOF {
                        ended = true
                        return
                    }
                    try check(status, "read the audio file")
                    guard packet.pointee.stream_index == inputStreamIndex else {
                        api.av_packet_unref(packet)
                        continue
                    }
                    let stamp = packet.pointee.pts != TRAIL_AV_NOPTS_VALUE ? packet.pointee.pts : packet.pointee.dts
                    let local = UInt64(max(0, api.av_rescale_q(stamp, inputTimeBase, AVRational(num: 1, den: 1_000_000_000))))
                    held = local + startNanoseconds
                }
                guard let time = held, time <= limit else { return }
                // Shift onto the video's clock, in the output stream's time base.
                let shift = api.av_rescale_q(Int64(startNanoseconds), AVRational(num: 1, den: 1_000_000_000), outputStream.pointee.time_base)
                if packet.pointee.pts != TRAIL_AV_NOPTS_VALUE {
                    packet.pointee.pts = api.av_rescale_q(packet.pointee.pts, inputTimeBase, outputStream.pointee.time_base) + shift
                }
                if packet.pointee.dts != TRAIL_AV_NOPTS_VALUE {
                    packet.pointee.dts = api.av_rescale_q(packet.pointee.dts, inputTimeBase, outputStream.pointee.time_base) + shift
                }
                packet.pointee.duration = api.av_rescale_q(packet.pointee.duration, inputTimeBase, outputStream.pointee.time_base)
                packet.pointee.stream_index = outputStream.pointee.index
                packet.pointee.pos = -1
                held = nil
                let status = api.av_interleaved_write_frame(output, packet)
                api.av_packet_unref(packet)
                try check(status, "write an audio packet")
            }
        }

        /// Writes the rest that starts before the video's end; what runs past it is left out.
        func finish(endNanoseconds: UInt64, into output: UnsafeMutablePointer<AVFormatContext>) throws {
            if endNanoseconds > 0 {
                try copy(upTo: endNanoseconds - 1, into: output)
            }
            close()
        }

        private func close() {
            let api = library.api
            if packet != nil { api.av_packet_free(&packet) }
            if input != nil { api.avformat_close_input(&input) }
            outputStream = nil
        }

        private func check(_ status: Int32, _ step: String) throws {
            guard status < 0 else { return }
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "libavformat could not \(step): \(library.describe(status)) (\(status)).",
                details: [.init(key: "capability", value: "screenVideoExport")]
            )
        }

        private func failure(_ step: String) -> TrailError {
            TrailError(code: .hostTransportUnavailable, message: "libavformat could not \(step).")
        }
    }
#endif
