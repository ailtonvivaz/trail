#if os(Linux)
    import CTrailFFmpeg
    import Foundation
    import TrailCaptureFrame
    import TrailRuntime

    /// A single-display video exported in its device frame off the Mac: every recorded segment
    /// decoded (libavcodec), each picture drawn with cairo (`CaptureFrameCairoRenderer`, measured as
    /// the Mac measures it), encoded again as H.264 (libx264) and written as a plain MP4 with its index
    /// up front. At a constant 30 fps, as the Mac's composition, so turns animate where the screen
    /// stood still; each instant shows the last real picture, the first one held from zero.
    package enum FramedVideoExport {
        package struct Segment: Sendable {
            package let file: URL
            /// Where the segment's first real picture lands on the video's clock.
            package let startNanoseconds: UInt64
            package let width: Int
            package let height: Int

            package init(file: URL, startNanoseconds: UInt64, width: Int, height: Int) {
                self.file = file
                self.startNanoseconds = startNanoseconds
                self.width = width
                self.height = height
            }
        }

        package struct Result: Sendable {
            package let width: Int
            package let height: Int
            package let frames: UInt64
            package let byteCount: UInt64
        }

        package static let framesPerSecond: Int32 = 30

        package static func export(
            segments: [Segment],
            durationNanoseconds: UInt64,
            timeline: CaptureTimeline,
            shell: DeviceShell,
            style: CaptureStyle,
            audio: ExportAudio? = nil,
            to file: URL
        ) throws -> Result {
            let ordered = segments.sorted { $0.startNanoseconds < $1.startNanoseconds }
            guard let first = ordered.first, durationNanoseconds > 0 else {
                throw TrailError(code: .invalidArgument, message: "The video has no recorded frames to export.")
            }
            let codec = try FFmpegCodecLibrary.shared.get()
            let muxer = try FFmpegMuxerLibrary.shared.get()
            let art: CaptureFrameCairoArt
            do {
                art = try CaptureFrameCairoArt.render(
                    shell: shell,
                    displayPixels: CGSize(width: first.width, height: first.height)
                )
            } catch {
                throw drawingError(error)
            }
            let renderer = CaptureFrameCairoRenderer(
                art: art,
                timeline: timeline,
                style: style,
                durationNanoseconds: durationNanoseconds,
                forVideo: true
            )
            let width = Int(renderer.canvas.width), height = Int(renderer.canvas.height)
            let job = try FramedVideoJob(codec: codec, muxer: muxer, width: width, height: height, audio: audio, file: file)
            do {
                let pictures = SegmentPictures(codec: codec, muxer: muxer, segments: ordered)
                defer { pictures.close() }
                let step = UInt64(1_000_000_000 / UInt64(framesPerSecond))
                let count = max(1, Int((durationNanoseconds + step - 1) / step))
                var screen: CaptureFrameScreen?
                for index in 0 ..< count {
                    let t = UInt64(index) * step
                    // The last real picture at `t`; before the first one, the first one.
                    while let next = try pictures.peek(), next.time <= t || screen == nil {
                        screen = try pictures.take()
                        if next.time > t { break }
                    }
                    let picture: CairoSurface
                    do {
                        picture = try renderer.image(screen: screen?.surface, at: t)
                    } catch {
                        throw drawingError(error)
                    }
                    try job.encode(picture, index: Int64(index))
                }
                return try job.finish(endNanoseconds: durationNanoseconds)
            } catch {
                job.abandon()
                removeFailedExport(file)
                throw error
            }
        }

        private static func drawingError(_ error: any Error) -> TrailError {
            if case let CaptureFrameDrawingFailure.cairoUnavailable(reason) = error {
                return TrailError(
                    code: .capabilityUnavailable,
                    message: "Drawing the device frame needs cairo (the libcairo2 package); export without a frame (framed false) for the screen alone.",
                    details: [.init(key: "reason", value: reason)]
                )
            }
            return TrailError(code: .internal, message: "The framed video's picture could not be drawn.")
        }

        private static func removeFailedExport(_ file: URL) {
            guard FileManager.default.fileExists(atPath: file.path) else { return }
            do {
                try FileManager.default.removeItem(at: file)
            } catch {
                MediaLog.recording.debug(
                    "Failed framed export could not be removed; file=\(file.lastPathComponent, privacy: .private) cause=\(error: error)"
                )
            }
        }
    }

    /// libavcodec and libswscale, loaded once per process (`trail_ffmpeg_load` is shared with the
    /// mirror's encoder and returns the same table).
    struct FFmpegCodecLibrary: @unchecked Sendable {
        let api: TrailFFmpegAPI

        static let shared: Swift.Result<FFmpegCodecLibrary, TrailError> = {
            var reason = [CChar](repeating: 0, count: 512)
            guard let loaded = trail_ffmpeg_load(&reason, reason.count) else {
                let text = String(decoding: reason.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                MediaLog.recording.notice("FFmpeg codecs unavailable; no framed video export on this host", [
                    "reason": .private(text),
                ])
                return .failure(TrailError(
                    code: .capabilityUnavailable,
                    message: "A framed video on Linux needs FFmpeg's libavcodec 60 and libswscale 7 (packages libavcodec60 and libswscale7 on Ubuntu and Debian).",
                    details: [
                        .init(key: "capability", value: "screenVideoExport"),
                        .init(key: "reason", value: text),
                    ]
                ))
            }
            return .success(FFmpegCodecLibrary(api: loaded.pointee))
        }()

        func describe(_ code: Int32) -> String {
            var buffer = [CChar](repeating: 0, count: 256)
            _ = api.av_strerror(code, &buffer, buffer.count)
            return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }

        func check(_ status: Int32, _ step: String) throws {
            guard status < 0 else { return }
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "FFmpeg could not \(step): \(describe(status)) (\(status)).",
                details: [.init(key: "capability", value: "screenVideoExport")]
            )
        }
    }

    /// A decoded screen picture and when it lands on the video's clock.
    struct CaptureFrameScreen {
        let surface: CairoSurface
        let time: UInt64
    }

    /// The recorded segments' pictures in order, decoded one ahead: each segment opens on a black
    /// picture before its first real one (2 ms after its start, the writer rounds to 1/600 s), which
    /// is skipped.
    private final class SegmentPictures {
        private let codec: FFmpegCodecLibrary
        private let muxer: FFmpegMuxerLibrary
        private var segments: ArraySlice<FramedVideoExport.Segment>
        private var decoder: SegmentDecoder?
        private var next: CaptureFrameScreen?

        init(codec: FFmpegCodecLibrary, muxer: FFmpegMuxerLibrary, segments: [FramedVideoExport.Segment]) {
            self.codec = codec
            self.muxer = muxer
            self.segments = segments[...]
        }

        func peek() throws -> CaptureFrameScreen? {
            if next == nil { next = try read() }
            return next
        }

        func take() throws -> CaptureFrameScreen? {
            let picture = try peek()
            next = nil
            return picture
        }

        func close() {
            decoder?.close()
            decoder = nil
        }

        private func read() throws -> CaptureFrameScreen? {
            while true {
                if decoder == nil {
                    guard let segment = segments.popFirst() else { return nil }
                    decoder = try SegmentDecoder(codec: codec, muxer: muxer, segment: segment)
                }
                guard let decoder else { return nil }
                if let picture = try decoder.next() {
                    return picture
                }
                decoder.close()
                self.decoder = nil
            }
        }
    }

    /// One segment's file, demuxed and decoded to BGRA cairo surfaces of its visible size.
    private final class SegmentDecoder {
        private let codec: FFmpegCodecLibrary
        private let muxer: FFmpegMuxerLibrary
        private let segment: FramedVideoExport.Segment
        private var input: UnsafeMutablePointer<AVFormatContext>?
        private var context: UnsafeMutablePointer<AVCodecContext>?
        private var packet: UnsafeMutablePointer<AVPacket>?
        private var frame: UnsafeMutablePointer<AVFrame>?
        /// The converted picture, in FFmpeg's padded buffer: swscale may write past a row's end.
        private var converted: UnsafeMutablePointer<AVFrame>?
        private var scaler: OpaquePointer?
        private var streamIndex: Int32 = 0
        private var timeBase = AVRational(num: 1, den: 1)
        private var draining = false
        private var finished = false

        init(codec: FFmpegCodecLibrary, muxer: FFmpegMuxerLibrary, segment: FramedVideoExport.Segment) throws {
            self.codec = codec
            self.muxer = muxer
            self.segment = segment
            let api = codec.api
            var input: UnsafeMutablePointer<AVFormatContext>?
            try codec.check(muxer.api.avformat_open_input(&input, segment.file.path, nil, nil), "open a video segment")
            self.input = input
            guard let opened = input else { throw closed() }
            try codec.check(muxer.api.avformat_find_stream_info(opened, nil), "read a video segment's stream")
            var found: UnsafeMutablePointer<AVStream>?
            for index in 0 ..< Int(opened.pointee.nb_streams) {
                if let stream = opened.pointee.streams[index], stream.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_VIDEO {
                    found = stream
                    streamIndex = Int32(index)
                    break
                }
            }
            guard let stream = found, let parameters = stream.pointee.codecpar else {
                throw TrailError(code: .protocolMismatch, message: "A video segment holds no video track.")
            }
            timeBase = stream.pointee.time_base
            guard let decoderCodec = api.avcodec_find_decoder(parameters.pointee.codec_id) else {
                throw TrailError(
                    code: .capabilityUnavailable,
                    message: "FFmpeg on this host has no decoder for the recorded video.",
                    details: [.init(key: "capability", value: "screenVideoExport")]
                )
            }
            guard let context = api.avcodec_alloc_context3(decoderCodec),
                  let packet = api.av_packet_alloc(),
                  let frame = api.av_frame_alloc()
            else {
                throw TrailError(code: .hostTransportUnavailable, message: "FFmpeg could not allocate the video decoder.")
            }
            self.context = context
            self.packet = packet
            self.frame = frame
            try codec.check(api.avcodec_parameters_to_context(context, parameters), "configure the video decoder")
            try codec.check(api.avcodec_open2(context, decoderCodec, nil), "open the video decoder")
        }

        deinit {
            close()
        }

        /// The next real picture of the segment, or nil at its end.
        func next() throws -> CaptureFrameScreen? {
            let api = codec.api
            guard let input, let context, let packet, let frame else { return nil }
            while !finished {
                let received = api.avcodec_receive_frame(context, frame)
                if received >= 0 {
                    defer { api.av_frame_unref(frame) }
                    let stamp = frame.pointee.best_effort_timestamp != TRAIL_AV_NOPTS_VALUE
                        ? frame.pointee.best_effort_timestamp : frame.pointee.pts
                    guard stamp != TRAIL_AV_NOPTS_VALUE else { continue }
                    let time = UInt64(max(0, muxer.api.av_rescale_q(stamp, timeBase, AVRational(num: 1, den: 1_000_000_000))))
                    // The black picture each segment opens on, before its first real one.
                    guard time >= segment.startNanoseconds + 2_000_000 else { continue }
                    return CaptureFrameScreen(surface: try surface(of: frame), time: time)
                }
                if received == TRAIL_AVERROR_EOF {
                    finished = true
                    break
                }
                guard received == TRAIL_AVERROR_EAGAIN else {
                    try codec.check(received, "decode a recorded picture")
                    continue
                }
                if draining { finished = true; break }
                let read = muxer.api.av_read_frame(input, packet)
                if read == TRAIL_AVERROR_EOF {
                    draining = true
                    try codec.check(api.avcodec_send_packet(context, nil), "drain the video decoder")
                    continue
                }
                try codec.check(read, "read a video segment")
                defer { api.av_packet_unref(packet) }
                guard packet.pointee.stream_index == streamIndex else { continue }
                try codec.check(api.avcodec_send_packet(context, packet), "decode a recorded access unit")
            }
            return nil
        }

        /// The decoded picture converted to BGRA, cropped to the segment's visible size (an encoder
        /// pads to its block size on the right and bottom).
        private func surface(of frame: UnsafeMutablePointer<AVFrame>) throws -> CairoSurface {
            let api = codec.api
            let decodedWidth = Int(frame.pointee.width), decodedHeight = Int(frame.pointee.height)
            let width = segment.width > 0 ? min(segment.width, decodedWidth) : decodedWidth
            let height = segment.height > 0 ? min(segment.height, decodedHeight) : decodedHeight
            let surface: CairoSurface
            do {
                surface = try CairoSurface.make(width: width, height: height)
            } catch {
                throw TrailError(code: .internal, message: "The recorded picture has no surface to decode into.")
            }
            if converted == nil || converted?.pointee.width != Int32(width) || converted?.pointee.height != Int32(height) {
                if converted != nil { api.av_frame_free(&converted) }
                guard let made = api.av_frame_alloc() else {
                    throw TrailError(code: .hostTransportUnavailable, message: "FFmpeg could not allocate the converted picture.")
                }
                converted = made
                made.pointee.format = AV_PIX_FMT_BGRA.rawValue
                made.pointee.width = Int32(width)
                made.pointee.height = Int32(height)
                try codec.check(api.av_frame_get_buffer(made, 0), "allocate the converted picture")
            }
            guard let converted, let convertedPixels = converted.pointee.data.0 else { throw closed() }
            scaler = api.sws_getCachedContext(
                scaler,
                Int32(width), Int32(height), AVPixelFormat(rawValue: frame.pointee.format),
                Int32(width), Int32(height), AV_PIX_FMT_BGRA,
                2, // SWS_BILINEAR (no scaling happens; the flag picks the chroma filter)
                nil, nil, nil
            )
            guard let scaler else {
                throw TrailError(code: .hostTransportUnavailable, message: "The recorded picture's colour converter could not be created.")
            }
            let sources: [UnsafePointer<UInt8>?] = [
                UnsafePointer(frame.pointee.data.0), UnsafePointer(frame.pointee.data.1),
                UnsafePointer(frame.pointee.data.2), UnsafePointer(frame.pointee.data.3),
            ]
            let sourceStrides = [frame.pointee.linesize.0, frame.pointee.linesize.1, frame.pointee.linesize.2, frame.pointee.linesize.3]
            let destination: [UnsafeMutablePointer<UInt8>?] = [convertedPixels, nil, nil, nil]
            let destinationStrides = [converted.pointee.linesize.0, 0, 0, 0]
            let rows = api.sws_scale(scaler, sources, sourceStrides, 0, Int32(height), destination, destinationStrides)
            guard rows == Int32(height) else {
                throw TrailError(code: .hostTransportUnavailable, message: "The recorded picture converted \(rows) of \(height) rows.")
            }
            // Opaque pixels, so BGRA is already cairo's premultiplied ARGB32.
            let sourceStride = Int(converted.pointee.linesize.0)
            try surface.writePixels { pixels, stride in
                for row in 0 ..< height {
                    (pixels + row * stride).update(from: convertedPixels + row * sourceStride, count: width * 4)
                }
            }
            return surface
        }

        func close() {
            let api = codec.api
            if let scaler { api.sws_freeContext(scaler) }
            scaler = nil
            if frame != nil { api.av_frame_free(&frame) }
            if converted != nil { api.av_frame_free(&converted) }
            if packet != nil { api.av_packet_free(&packet) }
            if context != nil { api.avcodec_free_context(&context) }
            if input != nil { muxer.api.avformat_close_input(&input) }
        }

        private func closed() -> TrailError {
            TrailError(code: .internal, message: "The video segment decoder is closed.")
        }
    }

    /// The encoder (libx264) and the MP4 muxer of one framed export.
    private final class FramedVideoJob {
        private let codec: FFmpegCodecLibrary
        private let muxer: FFmpegMuxerLibrary
        private let width: Int
        private let height: Int
        private let file: URL
        private var context: UnsafeMutablePointer<AVCodecContext>?
        private var picture: UnsafeMutablePointer<AVFrame>?
        private var packet: UnsafeMutablePointer<AVPacket>?
        private var scaler: OpaquePointer?
        private var output: UnsafeMutablePointer<AVFormatContext>?
        private var stream: UnsafeMutablePointer<AVStream>?
        private var frames: UInt64 = 0
        private var audioCopy: ExportAudioCopy?

        init(codec: FFmpegCodecLibrary, muxer: FFmpegMuxerLibrary, width: Int, height: Int, audio: ExportAudio?, file: URL) throws {
            self.codec = codec
            self.muxer = muxer
            self.width = width
            self.height = height
            self.file = file
            try open(audio: audio)
        }

        deinit {
            abandon()
        }

        private func open(audio: ExportAudio?) throws {
            let api = codec.api
            guard let encoder = api.avcodec_find_encoder_by_name("libx264") else {
                throw TrailError(
                    code: .capabilityUnavailable,
                    message: "A framed video on Linux needs FFmpeg's libx264 encoder.",
                    details: [.init(key: "capability", value: "screenVideoExport")]
                )
            }
            guard let context = api.avcodec_alloc_context3(encoder),
                  let picture = api.av_frame_alloc(),
                  let packet = api.av_packet_alloc()
            else {
                throw TrailError(code: .hostTransportUnavailable, message: "FFmpeg could not allocate the video encoder.")
            }
            self.context = context
            self.picture = picture
            self.packet = packet
            context.pointee.width = Int32(width)
            context.pointee.height = Int32(height)
            context.pointee.pix_fmt = AV_PIX_FMT_YUV420P
            context.pointee.time_base = AVRational(num: 1, den: FramedVideoExport.framesPerSecond)
            context.pointee.framerate = AVRational(num: FramedVideoExport.framesPerSecond, den: 1)
            context.pointee.bit_rate = Int64(CaptureFrameGeometry.exportBitRate(
                canvas: CGSize(width: width, height: height)
            ))
            context.pointee.gop_size = 2 * FramedVideoExport.framesPerSecond
            context.pointee.max_b_frames = 0
            // MP4 keeps the decoder configuration once, in its header (AV_CODEC_FLAG_GLOBAL_HEADER).
            context.pointee.flags |= 1 << 22
            var options: OpaquePointer?
            defer { api.av_dict_free(&options) }
            // veryfast: about twice as fast as fast here, at the same bit rate, so a phone-length video
            // exports in a minute or two on a laptop CPU.
            _ = api.av_dict_set(&options, "preset", "veryfast", 0)
            try codec.check(api.avcodec_open2(context, encoder, &options), "open the H.264 encoder")

            picture.pointee.format = AV_PIX_FMT_YUV420P.rawValue
            picture.pointee.width = Int32(width)
            picture.pointee.height = Int32(height)
            try codec.check(api.av_frame_get_buffer(picture, 0), "allocate the encoder's picture")

            var output: UnsafeMutablePointer<AVFormatContext>?
            try codec.check(muxer.api.avformat_alloc_output_context2(&output, nil, "mp4", file.path), "open an MP4 muxer")
            self.output = output
            guard let output, let stream = muxer.api.avformat_new_stream(output, nil), let parameters = stream.pointee.codecpar else {
                throw TrailError(code: .hostTransportUnavailable, message: "FFmpeg could not add the exported video stream.")
            }
            self.stream = stream
            try codec.check(api.avcodec_parameters_from_context(parameters, context), "describe the exported video stream")
            stream.pointee.time_base = context.pointee.time_base
            // The sound joins before the header: its stream is part of it.
            if let audio { audioCopy = ExportAudioCopy.attach(audio, library: muxer, to: output) }
            try codec.check(muxer.api.avio_open(&output.pointee.pb, file.path, AVIO_FLAG_WRITE), "create the exported video file")
            var header: OpaquePointer?
            defer { muxer.api.av_dict_free(&header) }
            // A plain MP4 with its index first: it opens and seeks at once in any player.
            _ = muxer.api.av_dict_set(&header, "movflags", "faststart", 0)
            try codec.check(muxer.api.avformat_write_header(output, &header), "write the exported video header")
        }

        func encode(_ canvas: CairoSurface, index: Int64) throws {
            let api = codec.api
            guard let context, let picture else { throw closed() }
            try codec.check(api.av_frame_make_writable(picture), "reuse the encoder's picture")
            scaler = api.sws_getCachedContext(
                scaler,
                Int32(width), Int32(height), AV_PIX_FMT_BGRA,
                Int32(width), Int32(height), AV_PIX_FMT_YUV420P,
                2, nil, nil, nil
            )
            guard let scaler else {
                throw TrailError(code: .hostTransportUnavailable, message: "The exported picture's colour converter could not be created.")
            }
            let destination = [picture.pointee.data.0, picture.pointee.data.1, picture.pointee.data.2, nil]
            let destinationStrides = [picture.pointee.linesize.0, picture.pointee.linesize.1, picture.pointee.linesize.2, 0]
            let rows = try canvas.readPixels { pixels, stride in
                api.sws_scale(scaler, [pixels, nil, nil, nil], [Int32(stride), 0, 0, 0], 0, Int32(height), destination, destinationStrides)
            }
            guard rows == Int32(height) else {
                throw TrailError(code: .hostTransportUnavailable, message: "The exported picture converted \(rows) of \(height) rows.")
            }
            picture.pointee.pts = index
            try codec.check(api.avcodec_send_frame(context, picture), "encode an exported picture")
            try drain()
        }

        private func drain() throws {
            let api = codec.api
            guard let context, let packet, let output, let stream else { throw closed() }
            while true {
                let status = api.avcodec_receive_packet(context, packet)
                if status == TRAIL_AVERROR_EAGAIN || status == TRAIL_AVERROR_EOF { return }
                try codec.check(status, "receive an exported packet")
                packet.pointee.pts = muxer.api.av_rescale_q(packet.pointee.pts, context.pointee.time_base, stream.pointee.time_base)
                packet.pointee.dts = muxer.api.av_rescale_q(packet.pointee.dts, context.pointee.time_base, stream.pointee.time_base)
                packet.pointee.duration = muxer.api.av_rescale_q(1, context.pointee.time_base, stream.pointee.time_base)
                packet.pointee.stream_index = stream.pointee.index
                let decodeTime = packet.pointee.dts
                let written = muxer.api.av_interleaved_write_frame(output, packet)
                api.av_packet_unref(packet)
                try codec.check(written, "write an exported packet")
                frames += 1
                if let audioCopy {
                    let time = muxer.api.av_rescale_q(decodeTime, stream.pointee.time_base, AVRational(num: 1, den: 1_000_000_000))
                    try audioCopy.copy(upTo: UInt64(max(0, time)), into: output)
                }
            }
        }

        func finish(endNanoseconds: UInt64) throws -> FramedVideoExport.Result {
            let api = codec.api
            guard let context, var output else { throw closed() }
            try codec.check(api.avcodec_send_frame(context, nil), "finish the H.264 stream")
            try drain()
            try audioCopy?.finish(endNanoseconds: endNanoseconds, into: output)
            audioCopy = nil
            try codec.check(muxer.api.av_write_trailer(output), "finish the exported video")
            try codec.check(muxer.api.avio_closep(&output.pointee.pb), "close the exported video")
            muxer.api.avformat_free_context(output)
            self.output = nil
            stream = nil
            release()
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            return FramedVideoExport.Result(
                width: width,
                height: height,
                frames: frames,
                byteCount: (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            )
        }

        /// Frees everything without a trailer; the caller removes the partial file.
        func abandon() {
            if let output {
                if output.pointee.pb != nil {
                    let status = muxer.api.avio_closep(&output.pointee.pb)
                    if status < 0 {
                        MediaLog.recording.debug(
                            "Abandoned framed export did not close its file; cause=\(codec.describe(status), privacy: .private)"
                        )
                    }
                }
                muxer.api.avformat_free_context(output)
                self.output = nil
                stream = nil
            }
            release()
        }

        private func release() {
            let api = codec.api
            if let scaler { api.sws_freeContext(scaler) }
            scaler = nil
            if picture != nil { api.av_frame_free(&picture) }
            if packet != nil { api.av_packet_free(&packet) }
            if context != nil { api.avcodec_free_context(&context) }
        }

        private func closed() -> TrailError {
            TrailError(code: .internal, message: "The framed export is already closed.")
        }
    }
#endif
